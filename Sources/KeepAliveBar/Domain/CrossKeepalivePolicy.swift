import Foundation

enum CrossKeepalivePolicy {
    static let window: TimeInterval = 5 * 3600
    // Claude 的 5h 窗口起点由服务端向下对齐到半点网格（实测相位随时间变化：:00/:30、:10/:40、:19/:49），
    // 所以"开火时刻"最多比"服务端记的窗口起点"晚 30 分钟。Codex 的窗口起点就是开火那一刻，没有这个偏差。
    static let grid: TimeInterval = 1800
    static let centerMinutes: Double = 150

    // 居中模式按参与保活的 AI 数平分 5 小时：两款 150 分钟，三款 100 分钟。
    static func centerSpacingMinutes(participants: Int) -> Double {
        window / 60 / Double(max(2, participants))
    }

    // “间隔大于 N 分钟”的可持续上限：两款 145 分钟，三款 95 分钟（比平分值少 5 分钟）。
    static func maxMinutes(participants: Int) -> Double {
        let center = centerSpacingMinutes(participants: participants)
        return max(center / 2, center - 5)
    }

    static func minutes(_ value: Double, participants: Int = 2) -> Double {
        min(maxMinutes(participants: participants), max(30, value.isFinite ? value : 120))
    }

    // 相位由已知的窗口边界反推（边界必在网格上）。观测到的边界带 ±1s 抖动
    //（01:09:59 / 01:10:00），先抹平到整分，否则会对齐到网格点前 1 秒开火，
    // 反被向下取整回上一个网格，白丢 30 分钟。
    private static func gridPhase(anchor: Date) -> TimeInterval {
        (anchor.timeIntervalSince1970 / 60).rounded() * 60
    }

    private static func gridRemainder(_ target: Date, phase: TimeInterval) -> TimeInterval {
        var rem = (target.timeIntervalSince1970 - phase).truncatingRemainder(dividingBy: grid)
        if rem < 0 { rem += grid }
        return rem
    }

    // 把目标时刻向上取整到网格点。
    static func alignedUp(_ target: Date, anchor: Date?) -> Date {
        guard let anchor else { return target }
        let rem = gridRemainder(target, phase: gridPhase(anchor: anchor))
        return rem == 0 ? target : target.addingTimeInterval(grid - rem)
    }

    // 把目标时刻取到最近的网格点；正好半格时取较早的点。
    static func alignedNearest(_ target: Date, anchor: Date?) -> Date {
        guard let anchor else { return target }
        let rem = gridRemainder(target, phase: gridPhase(anchor: anchor))
        let lower = target.addingTimeInterval(-rem)
        return rem <= grid / 2 ? lower : lower.addingTimeInterval(grid)
    }

    // 严格大于阈值：等于阈值时再等 1 秒，由现有 tick 执行。
    // 阈值比的是两侧**窗口起点**的实际差值，不是开火时刻的差值 —— 传入 gridAnchor 的一侧
    // 会把等待目标推到下一个网格点，让服务端最终记下的起点差仍然大于阈值。
    static func deferredUntil(now: Date, otherStart: Date?, minutes: Double, gridAnchor: Date? = nil, participants: Int = 2) -> Date? {
        guard let start = otherStart, start <= now else { return nil }
        let target = start.addingTimeInterval(Self.minutes(minutes, participants: participants) * 60 + 1)
        let deadline = alignedUp(target, anchor: gridAnchor)
        return now < deadline ? deadline : nil
    }

    // 居中模式：目标是其他 AI 最新窗口起点之后 spacingMinutes（两款 150、三款 100），不加严格大于的 1 秒。
    // 其他方到期后会立刻续窗，下一轮起点 = 本轮起点 + 5 小时。目标若落在某方当前或下一轮起点附近
    //（相距不到半个间隔），这个位置已被占用，就顺延一个间隔再看，直到落入空位。例：三方时 #03 05:10 开窗、
    // Codex 06:50 到期续窗，#01 的目标不是 06:50（与 Codex 同刻），而是 08:30，三者重置相隔 100 分钟。
    // 逾期超过一个间隔仍未续窗的一方，下一轮起点未知，不参与占位判断。
    // Claude 侧把目标取到最近网格点；若最近点已经过去，立即开火即可，因为此时开火
    // 仍会落入该网格对应的 [G, G + 30m) 区间。Codex 侧没有网格，直接使用目标时刻。
    static func centeredDeferredUntil(now: Date, otherStarts: [Date], gridAnchor: Date? = nil,
                                      spacingMinutes: Double = centerMinutes) -> Date? {
        guard let latest = otherStarts.max(), latest <= now else { return nil }
        let spacing = spacingMinutes * 60
        let occupied = otherStarts.filter { $0.addingTimeInterval(window + spacing) > now }
        var target = latest.addingTimeInterval(spacing)
        var moves = 0
        while moves < occupied.count, occupied.contains(where: { cycleDistance(target, $0) < spacing / 2 }) {
            target = target.addingTimeInterval(spacing)
            moves += 1
        }
        let deadline = alignedNearest(target, anchor: gridAnchor)
        return now < deadline ? deadline : nil
    }

    static func centeredDeferredUntil(now: Date, otherStart: Date?, gridAnchor: Date? = nil,
                                      spacingMinutes: Double = centerMinutes) -> Date? {
        centeredDeferredUntil(now: now, otherStarts: otherStart.map { [$0] } ?? [], gridAnchor: gridAnchor,
                              spacingMinutes: spacingMinutes)
    }

    // 两个时刻在 5 小时周期上的最近距离（每一方每 5 小时开一次窗）。
    private static func cycleDistance(_ a: Date, _ b: Date) -> TimeInterval {
        var d = a.timeIntervalSince(b).truncatingRemainder(dividingBy: window)
        if d < 0 { d += window }
        return min(d, window - d)
    }

    // 睡眠恢复/同时过期时，先到期者优先；有未知时间或同刻时按 Claude → Codex → Antigravity 的固定顺序。
    // candidates 须按该固定顺序排列。
    static func firstDue(_ candidates: [(kind: AIKind, end: Date?)]) -> AIKind? {
        firstDue(candidates, end: { $0.end })?.kind
    }

    static func firstDue<T>(_ candidates: [T], end: (T) -> Date?) -> T? {
        guard !candidates.contains(where: { end($0) == nil }) else { return candidates.first }
        return candidates.min { (end($0) ?? .distantPast) < (end($1) ?? .distantPast) }
    }

    static func claudeFirst(claudeEnd: Date?, codexEnd: Date?) -> Bool {
        firstDue([(.claude, claudeEnd), (.codex, codexEnd)]) == .claude
    }
}
