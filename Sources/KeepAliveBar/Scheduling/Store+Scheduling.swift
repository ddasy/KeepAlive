import Foundation

extension Store {
    func autoEnabled(_ kind: AIKind) -> Bool {
        switch kind {
        case .claude: return claudeAutoEnabled
        case .codex: return codexAutoEnabled
        case .antigravity: return antigravityAutoEnabled
        }
    }

    // 参与交叉保活的 AI：开启了保活的那几款（Antigravity 还要求本机有 agy）。至少两款时交叉生效。
    var crossParticipants: [AIKind] {
        AIKind.allCases.filter { autoEnabled($0) && ($0 != .antigravity || antigravityAvailable) }
    }
    var crossActive: Bool { crossKeepaliveEnabled && !paused && crossParticipants.count >= 2 }
    var crossSpacingParticipants: Int { max(2, crossParticipants.count) }
    var crossCenterMinutes: Double {
        CrossKeepalivePolicy.centerSpacingMinutes(participants: crossSpacingParticipants)
    }
    var crossMaxIntervalMinutes: Double {
        CrossKeepalivePolicy.maxMinutes(participants: crossSpacingParticipants)
    }
    // 保存的阈值不改；参与者变多导致不可持续时按上限生效。
    var effectiveCrossIntervalMinutes: Double {
        CrossKeepalivePolicy.minutes(crossIntervalMinutes, participants: crossSpacingParticipants)
    }

    var claudeIsDue: Bool {
        windowEnd.map { Date().timeIntervalSince($0) >= bufferSec } ?? (lastRefresh != nil && fiveReset == nil)
    }
    var codexIsDue: Bool {
        codexWindowClosed || (codexPrimaryReset.map { Date().timeIntervalSince($0) >= codexBufferSec } ?? false)
    }
    func isDue(_ kind: AIKind) -> Bool {
        switch kind {
        case .claude: return claudeIsDue
        case .codex: return codexIsDue
        case .antigravity: return antigravityIsDue
        }
    }

    func crossWindowStart(_ kind: AIKind) -> Date? {
        // 重置时间减 5h 是服务端周期起点；只在没有真值时用成功发送时间兜底。
        let end: Date?, fire: Date?
        switch kind {
        case .claude: end = windowEnd; fire = lastFire
        case .codex: end = codexCrossWindowEnd; fire = codexLastFire
        case .antigravity: end = antigravityCrossWindowEnd; fire = antigravityLastFire
        }
        if let end, !(fire.map { $0 > end } ?? false) {
            return end.addingTimeInterval(-CrossKeepalivePolicy.window)
        } else {
            return fire
        }
    }

    // 以其他参与者中最新的窗口起点为参照：两款时就是“对方”，三款时最近开窗的那一个约束最紧。
    func crossWaitUntil(_ kind: AIKind) -> Date? {
        guard crossActive, crossParticipants.contains(kind) else { return nil }
        let now = Date()
        let otherStart = crossParticipants.filter { $0 != kind }.compactMap(crossWindowStart).max()
        if crossCentered {
            return CrossKeepalivePolicy.centeredDeferredUntil(
                now: now,
                otherStart: otherStart,
                // Claude 侧服务端会把开火时刻向下取整到半小时网格；居中模式取最近网格，
                // 已经过了该网格时则立即开火，避免稳态每轮白等 30 分钟。
                gridAnchor: kind == .claude ? windowEnd : nil,
                spacingMinutes: crossCenterMinutes)
        }
        return CrossKeepalivePolicy.deferredUntil(
            now: now,
            otherStart: otherStart,
            minutes: effectiveCrossIntervalMinutes,
            // Claude 侧按服务端网格对齐等待目标，否则开火时刻被向下取整、实际起点差恒小于阈值
            //（实测卡死在 1h50m）。Codex/Antigravity 的窗口起点等于开火时刻，无需对齐。
            gridAnchor: kind == .claude ? windowEnd : nil)
    }

    func crossAllowsFire(_ kind: AIKind) -> Bool {
        guard let until = crossWaitUntil(kind) else { return true }
        let who = kind.title
        if lastCrossWaitLog[who] != until {
            lastCrossWaitLog[who] = until
            let spacing = crossCentered
                ? "间隔尽量接近 \(Int(crossCenterMinutes)) 分钟"
                : "间隔须大于 \(Int(effectiveCrossIntervalMinutes)) 分钟"
            log("CROSS \(who) 交叉保活：延后至 \(fmt(until))，\(spacing)")
        }
        return false
    }

    private func lastKeepaliveAttempt(_ kind: AIKind) -> Date? {
        switch kind {
        case .claude: return lastAttempt
        case .codex: return codexLastAttempt
        case .antigravity: return antigravityLastAttempt
        }
    }

    func weeklyBlocked(_ kind: AIKind) -> Bool {
        switch kind {
        case .claude: return claudeWeeklyBlocked
        case .codex: return codexWeeklyBlocked
        case .antigravity: return antigravityWeeklyBlocked
        }
    }

    private func crossDueEnd(_ kind: AIKind) -> Date? {
        switch kind {
        case .claude: return windowEnd
        case .codex: return codexPrimaryReset ?? codexCrossWindowEnd
        case .antigravity: return antigravityWindowEnd ?? antigravityCrossWindowEnd
        }
    }

    // 多款同时到期：先到期者先开火，其余让行。失败重试中、周限已满的一方不占优先权，避免别人一直饿死。
    func crossYieldsPriority(_ kind: AIKind) -> Bool {
        guard crossActive, crossParticipants.contains(kind), isDue(kind) else { return false }
        let rivals = crossParticipants.filter { other in
            guard other != kind, isDue(other), !weeklyBlocked(other) else { return false }
            if let attempt = lastKeepaliveAttempt(other), Date().timeIntervalSince(attempt) < retryIntervalSec { return false }
            return true
        }
        guard !rivals.isEmpty else { return false }
        let candidates = AIKind.allCases.filter { $0 == kind || rivals.contains($0) }
        return CrossKeepalivePolicy.firstDue(candidates.map { ($0, crossDueEnd($0)) }) != kind
    }

    var crossStatus: String {
        if paused { return "已暂停交叉调度" }
        let participants = crossParticipants
        if participants.count < 2 { return "至少开启两款 AI 的保活后生效" }
        for kind in participants where isDue(kind) {
            if let until = crossWaitUntil(kind) {
                return "\(kind.title) 交叉等待至 \(localMDHM(until))"
            }
        }
        let starts = participants.compactMap { kind in crossWindowStart(kind).map { (kind, $0) } }
        guard starts.count == participants.count else { return "当前实际间隔：暂无数据" }
        if starts.count == 2 {
            return "当前实际间隔：\(Store.dhm(abs(starts[0].1.timeIntervalSince(starts[1].1))))"
        }
        let sorted = starts.sorted { $0.1 < $1.1 }
        let gaps = zip(sorted, sorted.dropFirst()).map { a, b in
            "\(a.0.title)→\(b.0.title) \(Store.dhm(b.1.timeIntervalSince(a.1)))"
        }
        return "当前实际间隔：" + gaps.joined(separator: "，")
    }

    func tick() {
        now = Date()   // 登录到期提醒在暂停时也继续计时
        refreshLoginExpiryIfNeeded()
        expireTemporaryOrderIfNeeded()   // 排序属于展示，暂停时同样按到期恢复自动排序
        guard !paused else { return }   // 暂停：不联网、不续窗
        // 交叉模式需周期性读两边真值，识别用户在等待期间自行开启的新窗口。
        if crossActive, !crossRefreshing,
           lastCrossRefresh.map({ now.timeIntervalSince($0) >= 300 }) ?? true {
            crossRefreshing = true
            lastCrossRefresh = now
            Task {
                await refresh()
                crossRefreshing = false
                maybeAct()
                maybeActCodex()
            }
        }
        // Antigravity 额度：只显示时每 10 分钟、开启保活时每 5 分钟后台查一次（首个 tick 即查询）。
        // 到期判断用本地快照（maybeActAntigravity），真正开火前会再查一次确认。
        if monitoringEnabled {
            refreshAntigravityUsage(minInterval: antigravityAutoEnabled ? antigravityKeepalivePollSec : antigravityPollIntervalSec)
        }
        maybeActAntigravity()
        maybeAct()     // 只有到点了才会去联网确认并续窗
        // Codex 用量默认每 5 分钟查一次。但 Codex 的窗口是从**消息时刻**起算的
        //（Claude 是按半点对齐，03:31 发的消息落进 03:30–08:30，早发晚发不亏），
        // 所以 Codex 这边晚发一秒就真少一秒：实测 04:13:43 重置、5 分钟节奏到 04:17:03 才发现，
        // 这一轮白丢 3 分 23 秒。于是"已知窗口到点 / 服务端说没窗口"时把间隔收紧到 20s，
        // 平均损耗从 ~2.5 分钟降到 ~10 秒。开火成功后 reset 回到未来 → 自动恢复 300s 节奏。
        // 收紧只在真正等着开窗时生效：关掉 Codex 保活、周限已满、或正在开火时都不收紧，
        // 免得在"永远不会开火"的状态里 20s 一次空转（wham/usage 免费，但没必要）。
        let codexDue = codexAutoEnabled && !codexWeeklyBlocked && !codexActing
            && crossWaitUntil(.codex) == nil
            && ((codexPrimaryReset.map { now >= $0 } ?? false) || codexWindowClosed)
        let codexPollInterval: TimeInterval = codexDue ? 20 : 300
        if lastCodexPoll == nil || now.timeIntervalSince(lastCodexPoll!) >= codexPollInterval {
            lastCodexPoll = now
            Task { [weak self] in
                guard let self else { return }
                await self.readCodexUsage()
                self.maybeActCodex()
            }
        }
    }

    // MARK: 周限闸门
    // 周用量已 100%（Codex 侧即“剩余 0”）时，5h 窗口再怎么续也发不出消息 —— 直接不触发自动保活，
    // 免得每 3 分钟撞一次墙、白白刷错误日志。
    // 恢复条件：越过周重置时刻即解除。此后 Claude 会在下一次 refresh 拿到真实的新周用量，
    // Codex 的 rollout 快照同理（UI 的 rolledOff 判定用的也是这条规则），于是自然继续保活。
    // reset 未知（nil）而用量已满 → 保守拦下，等到拿到 reset 再说。
    nonisolated static func weeklyBlocked(_ pct: Double?, _ reset: Date?, _ now: Date) -> Bool {
        guard let p = pct, p >= 100 else { return false }
        guard let r = reset else { return true }
        return r.timeIntervalSince(now) > 0
    }
    var claudeWeeklyBlocked: Bool { Store.weeklyBlocked(sevenPct, sevenReset, now) }
    var codexWeeklyBlocked: Bool { Store.weeklyBlocked(codexWeeklyUsed, codexWeeklyReset, now) }

    // 接口查询成功但没有活动 5h 窗口、且本地也没有可恢复的 windowEnd：
    // 用一条 Haiku 消息激活窗口。lastAttempt/lastFire 防止接口数据传播延迟造成重复发送。
    func maybeBootstrapMissingWindow() {
        guard claudeAutoEnabled, !paused, windowEnd == nil, !anyKeepaliveActing else { return }
        guard !crossYieldsPriority(.claude), crossAllowsFire(.claude) else { return }
        if claudeWeeklyBlocked {
            log("BOOTSTRAP skip: Claude 周限 \(pctStr(sevenPct)) 已用尽（重置 \(fmt(sevenReset))）")
            return
        }
        let current = Date()
        let mostRecent = [lastAttempt, lastFire].compactMap { $0 }.max()
        if let recent = mostRecent, current.timeIntervalSince(recent) < retryIntervalSec { return }
        log("BOOTSTRAP: usage 查询成功但 windowEnd=nil → 用 Haiku 发送 Reply OK 激活 5 小时窗口")
        Task { await fire() }
    }

    // 纯本地判断：本地倒计时（对 windowEnd）是否已过。到点才触发一次“联网确认 + 续窗”，平时不联网。
    // 用粘滞的 windowEnd 而非原始 fiveReset：即使接口在过期后把 resets_at 变 null / 未来，
    // windowEnd 仍指向旧窗口末尾（已过去）→ 能持续触发续窗与退避重试，不会像旧代码那样卡死。
    func maybeAct() {
        guard claudeAutoEnabled, !paused, !anyKeepaliveActing, !crossRefreshing else { return }
        let now = Date()
        // 距上次“尝试”不足 retryIntervalSec 则不动（失败/未续窗时按此退避重试）
        if let la = lastAttempt, now.timeIntervalSince(la) < retryIntervalSec { return }
        guard let end = windowEnd else { return }   // 还没追踪任何活动窗口 → 不动
        // 周限已满：不必每 3 分钟联网撞一次墙，按 claudeWeeklyRecheckAt 稀疏复查（见 handleWindowClosed）
        if claudeWeeklyBlocked, let until = claudeWeeklyRecheckAt, now < until { return }
        if now.timeIntervalSince(end) >= bufferSec { // 本地倒计时已过窗口末尾 → 该确认并续窗
            guard !crossYieldsPriority(.claude), crossAllowsFire(.claude) else { return }
            log("maybeAct → handleWindowClosed (windowEnd=\(fmt(end)) 已过 \(Int(now.timeIntervalSince(end)))s)")
            Task { await handleWindowClosed() }
        }
    }

    // 到点了：先联网确认最新状态，再决定是否续窗。
    // refresh() 会在“确有活动窗口（重置在未来）”时把 windowEnd 推到未来——
    // 这只可能是用户自己开了新窗、或我们上次 fire 已成功。此时无需再发。
    // 否则 windowEnd 仍是过去（旧窗口已关且没新窗口）→ 续窗。这样不依赖 is_active，也不会误判活动期。
    func handleWindowClosed() async {
        guard claudeAutoEnabled, !paused, !anyKeepaliveActing else { return }
        acting = true
        defer { acting = false }
        guard await proxyEnabled() else {   // 前置条件：代理未开则跳过本次续窗
            lastAttempt = Date()            // 记一次尝试 → 按 retryIntervalSec 退避，避免 5s 一次刷日志
            log("WINDOW CLOSED but 代理未开启 → 跳过续窗，稍后重试")
            return
        }
        await refresh()   // 到点时联网取最新状态（会按需更新 windowEnd）
        if let end = windowEnd, end.timeIntervalSince(Date()) > bufferSec {
            log("窗口已（重新）激活 windowEnd=\(fmt(end)) util=\(pctStr(fivePct)) → 跳过续窗")
            return                                     // 已有活动新窗口（用户已开 / 上次 fire 已成功）
        }
        // 刚拿到最新周用量：满了就不发（发也发不出去），并把下次复查推远，等周重置时刻附近再来。
        if claudeWeeklyBlocked {
            lastAttempt = Date()
            let capped = min(Date().addingTimeInterval(1800),
                             (sevenReset ?? .distantFuture).addingTimeInterval(60))
            claudeWeeklyRecheckAt = max(capped, Date().addingTimeInterval(180))
            log("WINDOW CLOSED 但 Claude 周限 \(pctStr(sevenPct))（重置 \(fmt(sevenReset))）→ 跳过续窗，\(fmt(claudeWeeklyRecheckAt)) 复查")
            return
        }
        log("WINDOW CLOSED（windowEnd=\(fmt(windowEnd)) 最新 rawReset=\(fmt(fiveReset)) util=\(pctStr(fivePct))）→ fire")
        await fire()                                   // 旧窗口确已关闭且无新窗口 → 续窗
    }
}
