import Foundation

struct CrossParticipant {
    enum ID: Hashable {
        case provider(AIKind)
        case cage(String)
    }
    let id: ID
    let title: String
    let dueEnd: Date?
    let anchor: Date?
    let lastFire: Date?
    let lastAttempt: Date?
    let isDue: Bool
    let weeklyBlocked: Bool

    var windowStart: Date? {
        if let anchor, !(lastFire.map { $0 > anchor } ?? false) {
            return anchor.addingTimeInterval(-CrossKeepalivePolicy.window)
        }
        return lastFire
    }

    var gridAnchor: Date? {
        switch id {
        case .provider(.claude), .cage: return anchor
        default: return nil
        }
    }
}

extension Store {
    // 交叉保活只排列还能续窗的窗口：周限已用尽的一方（每个 Cage 账号单独判断）暂不计入参与数，
    // 也不作为其他方的等待参照；越过周重置时刻后自动重新加入。
    var crossParticipants: [CrossParticipant] {
        // Codex 只有周窗口时和 5h 窗口没有可交错的关系 → 不参与交叉保活
        keepaliveMembers.filter { !$0.weeklyBlocked && !($0.id == .provider(.codex) && !codexHasFiveHour) }
    }

    // 开启了保活的全部窗口，含周限已用尽的一方。
    var keepaliveMembers: [CrossParticipant] {
        var members: [CrossParticipant] = []
        if claudeAutoEnabled {
            if claudeLocalEnabled {
                let title = claudeCageEnabled ? "Claude 本地" : AIKind.claude.title
                members.append(.init(id: .provider(.claude), title: title, dueEnd: windowEnd,
                                     anchor: windowEnd, lastFire: lastFire, lastAttempt: lastAttempt,
                                     isDue: claudeLocalIsDue, weeklyBlocked: claudeLocalWeeklyBlocked))
            }
            if claudeCageEnabled {
                for row in readyCageAccounts {
                    let history = cageHistory[row.id]
                    let title = row.number.map { String(format: "Claude #%02d", $0) } ?? row.title
                    members.append(.init(id: .cage(row.id), title: title, dueEnd: history?.windowEnd,
                                         anchor: history?.windowEnd,
                                         lastFire: history?.lastFire, lastAttempt: history?.lastAttempt,
                                         isDue: cageIsDue(row.id), weeklyBlocked: cageWeeklyBlocked(row.id)))
                }
            }
        }
        if codexAutoEnabled {
            members.append(.init(id: .provider(.codex), title: AIKind.codex.title,
                                 dueEnd: codexPrimaryReset ?? codexCrossWindowEnd, anchor: codexCrossWindowEnd,
                                 lastFire: codexLastFire, lastAttempt: codexLastAttempt,
                                 isDue: codexIsDue, weeklyBlocked: codexWeeklyBlocked))
        }
        if antigravityAutoEnabled && antigravityAvailable {
            members.append(.init(id: .provider(.antigravity), title: AIKind.antigravity.title,
                                 dueEnd: antigravityWindowEnd ?? antigravityCrossWindowEnd, anchor: antigravityCrossWindowEnd,
                                 lastFire: antigravityLastFire, lastAttempt: antigravityLastAttempt,
                                 isDue: antigravityIsDue, weeklyBlocked: antigravityWeeklyBlocked))
        }
        return members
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

    var claudeLocalIsDue: Bool {
        windowEnd.map { Date().timeIntervalSince($0) >= bufferSec } ?? (lastRefresh != nil && fiveReset == nil)
    }
    var claudeIsDue: Bool {
        (claudeLocalEnabled && claudeLocalIsDue) || (claudeCageEnabled && cageCandidate != nil)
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

    private func crossID(_ kind: AIKind, cageAccount: CageAccount?) -> CrossParticipant.ID? {
        if kind == .claude {
            if let cageAccount { return .cage(cageAccount.id) }
            if !claudeLocalEnabled && claudeCageEnabled {
                return cageCandidate.map { .cage($0.id) }
            }
        }
        return .provider(kind)
    }

    private func waitUntil(_ member: CrossParticipant, among members: [CrossParticipant]) -> Date? {
        let otherStarts = members.filter { $0.id != member.id }.compactMap(\.windowStart)
        if crossCentered {
            return CrossKeepalivePolicy.centeredDeferredUntil(
                now: Date(), otherStarts: otherStarts, gridAnchor: member.gridAnchor,
                spacingMinutes: CrossKeepalivePolicy.centerSpacingMinutes(participants: members.count))
        }
        return CrossKeepalivePolicy.deferredUntil(now: Date(), otherStart: otherStarts.max(),
            minutes: crossIntervalMinutes, gridAnchor: member.gridAnchor, participants: members.count)
    }

    func crossWaitUntil(_ kind: AIKind, cageAccount: CageAccount? = nil) -> Date? {
        guard crossKeepaliveEnabled, !paused else { return nil }
        let members = crossParticipants
        guard members.count >= 2, let id = crossID(kind, cageAccount: cageAccount),
              let member = members.first(where: { $0.id == id }) else { return nil }
        return waitUntil(member, among: members)
    }

    func crossAllowsFire(_ kind: AIKind, cageAccount: CageAccount? = nil) -> Bool {
        guard let until = crossWaitUntil(kind, cageAccount: cageAccount) else { return true }
        let who = cageAccount?.title ?? kind.title
        if lastCrossWaitLog[who] != until {
            lastCrossWaitLog[who] = until
            let spacing = crossCentered
                ? "间隔尽量接近 \(Int(crossCenterMinutes)) 分钟"
                : "间隔须大于 \(Int(effectiveCrossIntervalMinutes)) 分钟"
            log("CROSS \(who) 交叉保活：延后至 \(fmt(until))，\(spacing)")
        }
        return false
    }

    func crossYieldsPriority(_ kind: AIKind, cageAccount: CageAccount? = nil) -> Bool {
        guard crossKeepaliveEnabled, !paused else { return false }
        let members = crossParticipants
        guard members.count >= 2, let id = crossID(kind, cageAccount: cageAccount),
              members.contains(where: { $0.id == id && $0.isDue }) else { return false }
        let candidates = members.filter { member in
            if member.id == id { return true }
            guard member.isDue, waitUntil(member, among: members) == nil else { return false }
            return member.lastAttempt.map { Date().timeIntervalSince($0) >= retryIntervalSec } ?? true
        }
        return CrossKeepalivePolicy.firstDue(candidates, end: \.dueEnd)?.id != id
    }

    var crossStatus: String {
        if paused { return "已暂停交叉调度" }
        let participants = crossParticipants
        if participants.count < 2 { return "至少两个保活窗口参与后生效" }
        for kind in participants where kind.isDue {
            if let until = waitUntil(kind, among: participants) {
                return "\(kind.title) 交叉等待至 \(localMDHM(until))"
            }
        }
        let starts = participants.compactMap { kind in kind.windowStart.map { (kind, $0) } }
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

    // Claude 用量定时查询的开关。本地凭据：与保活、交叉保活无关，没暂停就查；查询失败、被 429 限流时
    // 交给 scheduleRefreshRetry 的指数退避（3 分钟起翻倍、封顶 30 分钟），退避期间定时查询不插队。
    // Cage：暂保持原规则，只在交叉保活生效时每 5 分钟完整刷新全部账号。
    var claudeUsagePollEnabled: Bool {
        guard !paused else { return false }
        // 429 同样会排一个退避重试，所以只看有没有待执行的重试；不另看 usageRateLimited，
        // 免得某次 429 后没排上重试（例如恰好暂停）时定时查询永远停住。
        return (claudeLocalEnabled && refreshRetryTask == nil) || (claudeCageEnabled && crossActive)
    }

    // 交叉保活生效时，Codex / Antigravity 续窗要等正在进行的 Claude 定时查询读完真值再排间隔；
    // 不开交叉保活时 Claude 的读数与它们无关，不必等（Codex 窗口从发送时刻起算，晚一秒少一秒）。
    var keepaliveWaitsForPoll: Bool { periodicRefreshing && crossActive }

    // 定时查询每 5 分钟一次；任何一次完整刷新（启动、手动、失败重试等）都算数，从它重新计时。
    func periodicRefreshDue(at now: Date) -> Bool {
        lastFullRefresh.map { now.timeIntervalSince($0) >= 300 } ?? true
    }

    func tick() {
        now = Date()   // 登录到期提醒在暂停时也继续计时
        refreshLoginExpiryIfNeeded()
        expireTemporaryOrderIfNeeded()   // 排序属于展示，暂停时同样按到期恢复自动排序
        guard !paused else { return }   // 暂停：不联网、不续窗
        // Claude 用量每 5 分钟查一次（条件见 claudeUsagePollEnabled），既更新显示，
        // 也让保活和交叉保活识别用户自行开启的新窗口。
        // 本地凭据：有保活正在进行（含到点确认时它自己的查询）就先不查，免得两次查询并发、在 token 临近过期时误报需要重新登录。
        // Cage 暂保持原规则，不受此限（Cage 命令本身全局串行）。
        let pollLocal = claudeLocalEnabled && refreshRetryTask == nil && !anyKeepaliveActing
        let pollCage = claudeCageEnabled && crossActive
        if claudeUsagePollEnabled, !periodicRefreshing, pollLocal || pollCage,
           periodicRefreshDue(at: now) {
            periodicRefreshing = true
            lastFullRefresh = now
            Task {
                if pollLocal { await refreshClaudeUsage() }
                if pollCage { await refreshCageAccounts() }
                periodicRefreshing = false
                maybeAct()
                maybeActCodex()
            }
        }
        // Antigravity 额度：只显示时每 10 分钟、开启保活时每 5 分钟后台查一次（首个 tick 即查询）。
        // 到期判断用本地快照（maybeActAntigravity），真正开火前会再查一次确认。
        if monitoringEnabled {
            refreshAntigravityUsage(minInterval: antigravityAutoEnabled ? antigravityKeepalivePollSec : antigravityPollIntervalSec)
        }
        if claudeCageEnabled, !periodicRefreshing, !cageLoading, !acting,
           cagePolledAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            Task { await refreshCageAccounts(discoverOnly: true) }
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
    var claudeLocalWeeklyBlocked: Bool { Store.weeklyBlocked(sevenPct, sevenReset, now) }
    var claudeWeeklyBlocked: Bool {
        if claudeLocalEnabled && !claudeCageEnabled { return claudeLocalWeeklyBlocked }
        let cageBlocked = !readyCageAccounts.isEmpty && readyCageAccounts.allSatisfy { cageWeeklyBlocked($0.id) }
        if !claudeLocalEnabled { return cageBlocked }
        return claudeLocalWeeklyBlocked && cageBlocked
    }
    var codexWeeklyBlocked: Bool { Store.weeklyBlocked(codexWeeklyUsed, codexWeeklyReset, now) }

    // 接口查询成功但没有活动 5h 窗口、且本地也没有可恢复的 windowEnd：
    // 用一条 Haiku 消息激活窗口。lastAttempt/lastFire 防止接口数据传播延迟造成重复发送。
    func maybeBootstrapMissingWindow() {
        guard claudeLocalEnabled, claudeAutoEnabled, !paused, windowEnd == nil, !anyKeepaliveActing else { return }
        guard !crossYieldsPriority(.claude), crossAllowsFire(.claude) else { return }
        if claudeLocalWeeklyBlocked {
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
        if claudeLocalEnabled, maybeActLocal() { return }
        if claudeCageEnabled { maybeActCage() }
    }

    private func maybeActLocal() -> Bool {
        guard claudeAutoEnabled, !paused, !anyKeepaliveActing, !periodicRefreshing else { return false }
        let now = Date()
        // 距上次“尝试”不足 retryIntervalSec 则不动（失败/未续窗时按此退避重试）
        if let la = lastAttempt, now.timeIntervalSince(la) < retryIntervalSec { return false }
        guard let end = windowEnd else { return false }   // 还没追踪任何活动窗口 → 不动
        // 周限已满：不必每 3 分钟联网撞一次墙，按 claudeWeeklyRecheckAt 稀疏复查（见 handleWindowClosed）
        if claudeLocalWeeklyBlocked, let until = claudeWeeklyRecheckAt, now < until { return false }
        if now.timeIntervalSince(end) >= bufferSec { // 本地倒计时已过窗口末尾 → 该确认并续窗
            guard !crossYieldsPriority(.claude), crossAllowsFire(.claude) else { return false }
            log("maybeAct → handleWindowClosed (windowEnd=\(fmt(end)) 已过 \(Int(now.timeIntervalSince(end)))s)")
            Task { await handleWindowClosed() }
            return true
        }
        return false
    }

    // 到点了：先联网确认最新状态，再决定是否续窗。
    // refresh() 会在“确有活动窗口（重置在未来）”时把 windowEnd 推到未来——
    // 这只可能是用户自己开了新窗、或我们上次 fire 已成功。此时无需再发。
    // 否则 windowEnd 仍是过去（旧窗口已关且没新窗口）→ 续窗。这样不依赖 is_active，也不会误判活动期。
    func handleWindowClosed() async {
        guard claudeLocalEnabled else { return }
        let generation = claudeGeneration
        guard claudeAutoEnabled, !paused, !anyKeepaliveActing else { return }
        acting = true
        defer { acting = false }
        guard await proxyEnabled() else {   // 前置条件：代理未开则跳过本次续窗
            lastAttempt = Date()            // 记一次尝试 → 按 retryIntervalSec 退避，避免 5s 一次刷日志
            log("WINDOW CLOSED but 代理未开启 → 跳过续窗，稍后重试")
            return
        }
        guard generation == claudeGeneration else { return }
        await refresh()   // 到点时联网取最新状态（会按需更新 windowEnd）
        guard generation == claudeGeneration else { return }
        if let end = windowEnd, end.timeIntervalSince(Date()) > bufferSec {
            log("窗口已（重新）激活 windowEnd=\(fmt(end)) util=\(pctStr(fivePct)) → 跳过续窗")
            return                                     // 已有活动新窗口（用户已开 / 上次 fire 已成功）
        }
        // 刚拿到最新周用量：满了就不发（发也发不出去），并把下次复查推远，等周重置时刻附近再来。
        if claudeLocalWeeklyBlocked {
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
