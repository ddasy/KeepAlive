import Foundation

// 5 小时窗口到期、等待保活开启新窗口时卡片显示的状态。
enum PendingKeepalive: Equatable {
    case off            // 未开启自动保活
    case paused         // 保活已暂停
    case running        // 正在确认并保活
    case at(Date)       // 预计激活时间：保活规则允许发送的最早时刻
}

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

    // 代表 Claude 显示在菜单栏与自动排序中的账号：
    // 单选时沿用原规则；双开时从「本地 + 就绪 Cage 账号」里优先选周限未用尽且 5h 最早到期的一个。
    enum ClaudeDisplayRepresentative {
        case local
        case cage(CageAccount)
    }

    var claudeDisplayRepresentative: ClaudeDisplayRepresentative? {
        if claudeLocalEnabled && !claudeCageEnabled { return .local }
        if !claudeLocalEnabled && claudeCageEnabled { return cageDisplayAccount.map(ClaudeDisplayRepresentative.cage) }
        struct Candidate {
            let rep: ClaudeDisplayRepresentative
            let blocked: Bool
            let end: Date
            let rank: Int
        }
        var list: [Candidate] = [
            Candidate(rep: .local, blocked: claudeLocalWeeklyBlocked,
                      end: (fiveReset ?? windowEnd) ?? .distantFuture, rank: 0)
        ]
        for row in readyCageAccounts {
            let end = cageUsage[row.id]?.fiveReset ?? cageWindowEnd(row.id) ?? .distantFuture
            list.append(Candidate(rep: .cage(row), blocked: cageWeeklyBlocked(row.id),
                                  end: end, rank: (row.number ?? 0) + 1))
        }
        let pool = list.filter { !$0.blocked }
        let target = pool.isEmpty ? list : pool
        return target.min { ($0.end, $0.rank) < ($1.end, $1.rank) }?.rep ?? .local
    }

    private func orderEnd(_ kind: AIKind) -> Date? {
        switch kind {
        case .claude:
            switch claudeDisplayRepresentative {
            case .local: return fiveReset ?? windowEnd
            case .cage(let row): return cageUsage[row.id]?.fiveReset ?? cageWindowEnd(row.id)
            case nil: return nil
            }
        case .codex: return codexWindowClosed ? nil : codexPrimaryReset
        case .antigravity: return antigravityWindowEnd
        }
    }

    // 周限已用尽时 5 小时窗口同样发不出消息：显示上把 5 小时用量记为 100%，越过周重置时刻后恢复真实值。
    // 只用于显示（卡片、悬停快照、菜单栏填充、自动排序），保活判断仍使用原始数据。
    nonisolated static func fiveHourShown(_ used: Double?, weeklyFull: Bool) -> Double? { weeklyFull ? 100 : used }

    // 该 AI 在显示上是否按“周限已用尽”处理。跟随代表 Claude 显示的账号。
    func weeklyFull(_ kind: AIKind) -> Bool {
        switch kind {
        case .claude:
            switch claudeDisplayRepresentative {
            case .local: return claudeLocalWeeklyBlocked
            case .cage(let row): return cageWeeklyBlocked(row.id)
            case nil: return false
            }
        case .codex: return codexWeeklyBlocked
        case .antigravity: return antigravityWeeklyBlocked
        }
    }

    // MARK: 窗口到期后的保活说明
    // 5 小时窗口已到期（或尚未开始）时，卡片不再显示「重置 —」，改为说明下一次保活：
    // 预计激活时间 = 到期后的缓冲、失败退避、交叉保活等待中最晚的一个，与实际发送条件一致。
    // 周限用尽时由 weeklyFullInfo 说明，优先于这里。
    private func pendingKeepalive(enabled: Bool, running: Bool, earliest: [Date?]) -> PendingKeepalive {
        if !enabled { return .off }
        if paused { return .paused }
        if running { return .running }
        return .at(earliest.compactMap { $0 }.max() ?? now)
    }

    private func windowActive(_ ends: [Date?]) -> Bool { ends.contains { ($0 ?? .distantPast) > now } }

    // 本地 Claude：成功查询过、且没有仍在未来的重置时刻时才给出（未查询时保持「重置 —」）。
    var claudePendingKeepalive: PendingKeepalive? {
        guard lastRefresh != nil, !windowActive([fiveReset, windowEnd]) else { return nil }
        return pendingKeepalive(enabled: claudeAutoEnabled, running: acting || busyFiring, earliest: [
            windowEnd?.addingTimeInterval(bufferSec),
            lastAttempt?.addingTimeInterval(retryIntervalSec),
            crossWaitUntil(.claude)])
    }

    // 每个 Cage 账号单独计算，规则同本地 Claude。
    func cagePendingKeepalive(_ row: CageAccount) -> PendingKeepalive? {
        let id = row.id
        guard row.ready, let usage = cageUsage[id], !windowActive([usage.fiveReset, cageWindowEnd(id)]) else { return nil }
        return pendingKeepalive(enabled: claudeAutoEnabled, running: cageKeepaliveID == id, earliest: [
            cageWindowEnd(id)?.addingTimeInterval(bufferSec),
            cageHistory[id]?.lastAttempt?.addingTimeInterval(retryIntervalSec),
            crossWaitUntil(.claude, cageAccount: row)])
    }

    // Codex：服务端说没有活动窗口，或已知的重置时刻已过。
    var codexPendingKeepalive: PendingKeepalive? {
        let reset = codexWindowClosed ? nil : codexPrimaryReset
        guard codexWindowClosed || reset.map({ $0 <= now }) == true else { return nil }
        return pendingKeepalive(enabled: codexAutoEnabled, running: codexActing, earliest: [
            reset?.addingTimeInterval(codexBufferSec),
            codexLastAttempt?.addingTimeInterval(codexRetryIntervalSec),
            codexLastFire?.addingTimeInterval(codexMinRefireSec),
            crossWaitUntil(.codex)])
    }

    // Antigravity：只有负责保活的组（目前是 Gemini）的 5 小时行；其他组照常显示重置时间。
    func antigravityPendingKeepalive(_ quota: AntigravityQuota) -> PendingKeepalive? {
        guard quota.window == .fiveHour, AntigravityUsage.keepaliveModel(forGroup: quota.group) != nil,
              !windowActive([quota.resetsAt]) else { return nil }
        return pendingKeepalive(enabled: antigravityAutoEnabled, running: antigravityActing, earliest: [
            quota.resetsAt?.addingTimeInterval(antigravityBufferSec),
            antigravityLastAttempt?.addingTimeInterval(antigravityRetryIntervalSec),
            crossWaitUntil(.antigravity)])
    }

    private func orderUsed(_ kind: AIKind) -> Double? {
        let used: Double?
        switch kind {
        case .claude:
            switch claudeDisplayRepresentative {
            case .local: used = fivePct
            case .cage(let row): used = cageUsage[row.id]?.fivePct
            case nil: used = nil
            }
        case .codex: used = codexWindowClosed ? 0 : codexPrimaryUsed
        case .antigravity: used = antigravityFiveHourUsed
        }
        return Store.fiveHourShown(used, weeklyFull: weeklyFull(kind))
    }

    private var automaticOrder: [AIKind] {
        let kinds = orderableKinds
        // 周限用尽的一方按“5 小时已满、没有可等的到期时刻”参与排序，排到可用的一方之后。
        let entries = Dictionary(uniqueKeysWithValues: kinds.map {
            ($0, AutomaticOrder.Entry(end: weeklyFull($0) ? nil : orderEnd($0), used: orderUsed($0)))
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
        var deadlines: [Date] = []
        if claudeLocalEnabled, let d = claudeLoginExpiresAt { deadlines.append(d) }
        if claudeCageEnabled { deadlines.append(contentsOf: cageLoginDeadlines.values) }
        return LoginExpiry.needsReminder(deadlines.min(), now: now)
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
            return orderUsed(.claude)
        case .codex:
            let rolledOff = codexPrimaryReset.map { $0 <= now } ?? false
            return Store.fiveHourShown(rolledOff ? 0 : codexPrimaryUsed, weeklyFull: codexWeeklyBlocked)
        case .antigravity:
            return antigravityFiveHourUsed
        }
    }

    private var countdownTitle: String {
        if paused { return "⏸" }
        if hideCountdown { return "" }
        let kind = displayedFirst
        if kind == .claude {
            switch claudeDisplayRepresentative {
            case .local:
                if let until = crossWaitUntil(.claude), claudeLocalIsDue {
                    return "↔ " + Store.hhmm(until.timeIntervalSince(now))
                }
            case .cage(let row):
                if let until = crossWaitUntil(.claude, cageAccount: row), cageIsDue(row.id) {
                    return "↔ " + Store.hhmm(until.timeIntervalSince(now))
                }
            case nil:
                break
            }
        } else if let until = crossWaitUntil(kind), isDue(kind) {
            return "↔ " + Store.hhmm(until.timeIntervalSince(now))
        }
        let end: Date?
        switch kind {
        case .claude:
            switch claudeDisplayRepresentative {
            case .local: end = windowEnd
            case .cage(let row): end = cageWindowEnd(row.id)
            case nil: end = nil
            }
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
        if h >= 24 { return "\(h / 24)d\(String(format: "%02d", h % 24))h" }   // Codex 周窗口倒计时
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
