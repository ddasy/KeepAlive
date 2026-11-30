import Foundation

extension Store {
    // 可排序的 AI：本机没有 agy 时 Antigravity 不参与显示和排序。
    var orderableKinds: [AIKind] {
        antigravityAvailable ? AIKind.allCases : [.claude, .codex]
    }

    // 弹窗区块、菜单栏图标与倒计时共用的显示顺序。
    var displayedOrder: [AIKind] {
        let order: [AIKind]
        if !automaticSorting {
            order = aiOrder
        } else if let temporary = temporaryOrder, temporaryOrderUntil.map({ now < $0 }) ?? true {
            order = temporary
        } else {
            order = automaticOrder
        }
        return order.filter(orderableKinds.contains)
    }
    var displayedFirst: AIKind { displayedOrder.first ?? .claude }
    var displayedCodexFirst: Bool { displayedFirst == .codex }

    private func orderEnd(_ kind: AIKind) -> Date? {
        switch kind {
        case .claude: return fiveReset ?? windowEnd
        case .codex: return codexWindowClosed ? nil : codexPrimaryReset
        case .antigravity: return antigravityWindowEnd
        }
    }

    private func orderUsed(_ kind: AIKind) -> Double? {
        switch kind {
        case .claude: return fivePct
        case .codex: return codexWindowClosed ? 0 : codexPrimaryUsed
        case .antigravity: return antigravityFiveHourUsed
        }
    }

    private var automaticOrder: [AIKind] {
        let kinds = orderableKinds
        let entries = Dictionary(uniqueKeysWithValues: kinds.map {
            ($0, AutomaticOrder.Entry(end: orderEnd($0), used: orderUsed($0)))
        })
        let ordered = AutomaticOrder.order(current: aiOrder.filter(kinds.contains), now: now, entries: entries)
        return ordered + aiOrder.filter { !kinds.contains($0) }
    }

    private var temporaryDeadline: Date? {
        AutomaticOrder.temporaryDeadline(now: now, ends: orderableKinds.map(orderEnd))
    }

    // 把可见顺序合并回完整顺序：隐藏的 AI（没有 agy 时的 Antigravity）保持在末尾。
    private func fullOrder(_ visible: [AIKind]) -> [AIKind] {
        visible + aiOrder.filter { !visible.contains($0) }
    }

    // 弹窗上下移动一格：手动排序直接改 aiOrder；自动排序下只临时覆盖，任一 AI 的 5h 窗口到期后恢复。
    // 移回与自动排序一致的顺序视为取消临时顺序。
    func moveDisplayed(_ kind: AIKind, up: Bool) {
        var order = displayedOrder
        guard let index = order.firstIndex(of: kind) else { return }
        let target = up ? index - 1 : index + 1
        guard order.indices.contains(target) else { return }
        order.swapAt(index, target)
        guard automaticSorting else { aiOrder = fullOrder(order); return }
        guard order != automaticOrder.filter(orderableKinds.contains) else { clearTemporaryOrder(); return }
        temporaryOrder = fullOrder(order)
        temporaryOrderUntil = temporaryDeadline
    }

    // 兼容旧接口：把排第一的 AI 下移一格（两款时即交换）。
    func swapDisplayedOrder() {
        moveDisplayed(displayedFirst, up: false)
    }

    // 由 tick 调用：到期即清除；设置时没有未来窗口的，采用之后首个出现的窗口到期时刻。
    func expireTemporaryOrderIfNeeded() {
        guard temporaryOrder != nil else { return }
        if let until = temporaryOrderUntil {
            if now >= until { clearTemporaryOrder() }
        } else {
            temporaryOrderUntil = temporaryDeadline
        }
    }

    func clearTemporaryOrder() {
        if temporaryOrder != nil { temporaryOrder = nil }
        if temporaryOrderUntil != nil { temporaryOrderUntil = nil }
    }

    // 菜单栏标题与图标共用 displayedFirst，始终显示置顶 AI 的 5h 窗口。
    // 返回 "" 表示隐藏下行倒计时（时钟仍显示）；暂停态仍保留 ⏸——它是运行状态而非刷新时间，
    // 否则关掉保活后菜单栏毫无痕迹，容易忘了自己按过暂停。
    var loginExpiryWarning: Bool {
        LoginExpiry.needsReminder(claudeLoginExpiresAt, now: now)
    }

    var menuTitle: String {
        let title = countdownTitle
        guard loginExpiryWarning else { return title }
        return title.isEmpty ? "⚠︎" : "⚠︎ " + title
    }

    // 菜单栏倒计时的填充比例：必须与弹窗里那张卡片上置顶 AI 的 5h 用量条**逐字一致**——
    // Claude 用 fivePct，Codex 照抄 codexRow 的算法（只有快照过期 reset<=now 才归零；
    // codexWindowClosed 只改卡片上的说明文字，不动百分比）。没有数据返回 nil＝不填充。
    var menuUsagePercent: Double? {
        switch displayedFirst {
        case .claude:
            return fivePct
        case .codex:
            let rolledOff = codexPrimaryReset.map { $0 <= now } ?? false
            return rolledOff ? 0 : codexPrimaryUsed
        case .antigravity:
            return antigravityFiveHourUsed
        }
    }

    private var countdownTitle: String {
        if paused { return "⏸" }
        if hideCountdown { return "" }
        let kind = displayedFirst
        if let until = crossWaitUntil(kind), isDue(kind) {
            return "↔ " + Store.hhmm(until.timeIntervalSince(now))
        }
        let end: Date?
        switch kind {
        case .claude:
            end = windowEnd
        case .codex:
            if codexWindowClosed { return "now" }
            end = codexPrimaryReset
        case .antigravity:
            if antigravityWindowClosed { return "now" }
            end = antigravityWindowEnd
        }
        guard let end else { return "–" }
        let rem = end.timeIntervalSince(now)
        return rem <= 0 ? "now" : Store.hhmm(rem)       // 已过末尾 → "now"（等待续窗）
    }

    nonisolated static func hhmm(_ s: TimeInterval) -> String {
        let t = Int(max(0, s)); let h = t / 3600; let m = (t % 3600) / 60
        return h > 0 ? "\(h)h\(String(format: "%02d", m))m" : "\(m)m"
    }

    // 剩余时间：空格分隔，只从最高非零单位起显示（如 30m / 1h 35m / 1d 5h 55m）
    nonisolated static func dhm(_ s: TimeInterval) -> String {
        let t = Int(max(0, s))
        let d = t / 86400, h = (t % 86400) / 3600, m = (t % 3600) / 60
        if d > 0 { return "\(d)d \(h)h \(m)m" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}
