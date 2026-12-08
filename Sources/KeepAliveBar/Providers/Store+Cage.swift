import Foundation

enum ClaudeSource: String, CaseIterable, Hashable { case local, cage }

// Persisted keepalive anchors of one Cage account. Same meaning as the local windowEnd /
// lastAttempt / lastFire: windowEnd only moves to a future reset and stays put otherwise.
struct CageHistory: Codable {
    var windowEnd: Date?
    var lastAttempt: Date?
    var lastFire: Date?
}

// Latest /api/oauth/usage reading of one Cage account, kept like the local fivePct / fiveReset / ….
struct CageUsage {
    let fivePct: Double?
    let fiveReset: Date?
    let sevenPct: Double?
    let sevenReset: Date?
    let opusPct: Double?
    let opusReset: Date?
    let sonnetPct: Double?
    let sonnetReset: Date?
    let refreshedAt: Date

    init(_ u: UsageResponse, at date: Date) {
        fivePct = u.five_hour?.utilization;         fiveReset = parseISO(u.five_hour?.resets_at)
        sevenPct = u.seven_day?.utilization;        sevenReset = parseISO(u.seven_day?.resets_at)
        opusPct = u.seven_day_opus?.utilization;    opusReset = parseISO(u.seven_day_opus?.resets_at)
        sonnetPct = u.seven_day_sonnet?.utilization; sonnetReset = parseISO(u.seven_day_sonnet?.resets_at)
        refreshedAt = date
    }
}

// Each ready Cage account is an independent Claude environment running the local pipeline:
// read usage → keep a sticky windowEnd → after the buffer confirm online → send → read back.
// Only the transport differs: commands run through `cage account run` (CageClient) instead of
// the Mac's keychain and network. Cage's own quota cache is never consulted.
extension Store {
    var readyCageAccounts: [CageAccount] {
        guard cageRosterLoaded else { return [] }
        return cageAccounts.filter(\.ready)
    }

    func cageWindowEnd(_ id: String) -> Date? { cageHistory[id]?.windowEnd }

    func cageWeeklyBlocked(_ id: String) -> Bool {
        guard let usage = cageUsage[id] else { return false }
        return Self.weeklyBlocked(usage.sevenPct, usage.sevenReset, now)   // 与本地 claudeWeeklyBlocked 同一时钟
    }

    // Local claudeIsDue: the tracked window ended at least bufferSec ago, or a successful
    // reading found no active window (an active one would have set windowEnd).
    func cageIsDue(_ id: String) -> Bool {
        if let end = cageWindowEnd(id) { return Date().timeIntervalSince(end) >= bufferSec }
        return cageUsage[id] != nil
    }

    private func cageRetryReady(_ id: String) -> Bool {
        cageHistory[id]?.lastAttempt.map { Date().timeIntervalSince($0) >= retryIntervalSec } ?? true
    }

    // Weekly limit reached: recheck sparsely like the local claudeWeeklyRecheckAt.
    private func cageWeeklyRecheckPending(_ id: String) -> Bool {
        cageWeeklyBlocked(id) && (cageWeeklyRecheckAt[id].map { Date() < $0 } ?? false)
    }

    func earliestCageAccount(_ rows: [CageAccount]) -> CageAccount? {
        rows.min {
            (cageWindowEnd($0.id) ?? .distantPast, $0.number ?? 0) < (cageWindowEnd($1.id) ?? .distantPast, $1.number ?? 0)
        }
    }

    var cageCandidate: CageAccount? {
        let due = readyCageAccounts.filter {
            cageIsDue($0.id) && cageRetryReady($0.id) && !cageWeeklyRecheckPending($0.id)
        }
        // A delayed half-hour grid for one account must not block another eligible account.
        guard crossKeepaliveEnabled, !paused, due.count > 1 else { return earliestCageAccount(due) }
        let eligible = due.filter { crossWaitUntil(.claude, cageAccount: $0) == nil }
        return eligible.first { !crossYieldsPriority(.claude, cageAccount: $0) }
            ?? earliestCageAccount(eligible) ?? earliestCageAccount(due)
    }

    // 代表 Claude 显示在菜单栏的账号：优先周限未用尽的账号，其中最早到期的一个。
    var cageDisplayAccount: CageAccount? {
        let ready = readyCageAccounts
        return earliestCageAccount(ready.filter { !cageWeeklyBlocked($0.id) }) ?? earliestCageAccount(ready)
            ?? cageAccounts.first
    }
    // Same display sources as the local fivePct / fiveReset ?? windowEnd / windowEnd.
    var cageDisplayUsed: Double? { cageDisplayAccount.flatMap { cageUsage[$0.id]?.fivePct } }
    var cageDisplayOrderEnd: Date? {
        cageDisplayAccount.flatMap { cageUsage[$0.id]?.fiveReset ?? cageWindowEnd($0.id) }
    }
    var cageDisplayWindowEnd: Date? { cageDisplayAccount.flatMap { cageWindowEnd($0.id) } }
    var cageLastRefresh: Date? { readyCageAccounts.compactMap { cageUsage[$0.id]?.refreshedAt }.min() }

    // Called by cageHistory's didSet, like the local windowEnd persistence.
    func saveCageHistory() {
        if let data = try? JSONEncoder().encode(cageHistory) {
            preferences.set(data, forKey: "cageHistory")
        }
    }

    func applyCageRoster(_ rows: [CageAccount]) {
        cageAccounts = rows
        cageRosterLoaded = true
        let ids = Set(rows.map(\.id))
        cageHistory = cageHistory.filter { ids.contains($0.key) }
        cageUsage = cageUsage.filter { ids.contains($0.key) }
        cageErrors = cageErrors.filter { ids.contains($0.key) }
        cageLoginDeadlines = cageLoginDeadlines.filter { ids.contains($0.key) }
        cageLoginNextCheck = cageLoginNextCheck.filter { ids.contains($0.key) }
        cageWeeklyRecheckAt = cageWeeklyRecheckAt.filter { ids.contains($0.key) }
    }

    func cageCurrent(_ generation: Int) -> Bool {
        claudeCageEnabled && claudeGeneration == generation && !paused
    }

    // Every command that enters an account environment (usage, login status, send) goes through here.
    // `cage account run` starts Cage's environment when it is not running, so an account command runs only
    // right after the read-only `cage agent call status` reports the environment ready with its network
    // open. Otherwise nothing enters an account: a Cage stopped on purpose stays stopped, and a starting or
    // recovering one is given no extra work. v1.3.1 asked only after a failed command, so the first refresh
    // after Cage was stopped started it again.
    func cageAccountCommand<T>(_ generation: Int, _ body: () async throws -> T) async throws -> T {
        let state = (try? await cage.environment()) ?? CageEnvironment(ready: false, reason: "无法读取 Cage 环境状态")
        guard cageCurrent(generation) else { throw CancellationError() }
        guard state.ready else {
            let reason = (state.reason ?? "Cage 环境未就绪") + "，暂停 Cage 账号命令，恢复后自动继续"
            if cageEnvironmentNotice != reason { log("CAGE 环境检查：\(reason)") }
            cageEnvironmentNotice = reason
            throw CageError.environment(reason)
        }
        if cageEnvironmentNotice != nil { log("CAGE 环境检查：已就绪 → 恢复账号命令") }
        cageEnvironmentNotice = nil
        return try await body()
    }

    // Local refresh() for one account: same usage body, same sticky windowEnd rule.
    @discardableResult
    func refreshCageUsage(_ row: CageAccount, generation: Int) async -> Bool {
        let id = row.id
        do {
            let response = try await cageAccountCommand(generation) { try await cage.usage(id) }
            guard cageCurrent(generation), cageAccounts.contains(where: { $0.id == id }) else { return false }
            let reading = CageUsage(response, at: Date())
            cageUsage[id] = reading
            cageErrors[id] = nil
            // A new window can read 0% while its reset is already in the future; that is still active.
            let active = reading.fiveReset.map { $0 > reading.refreshedAt } ?? false
            if active { cageHistory[id, default: CageHistory()].windowEnd = reading.fiveReset }
            log("CAGE REFRESH \(row.shortName) ok five=\(pctStr(reading.fivePct)) week=\(pctStr(reading.sevenPct)) rawReset=\(fmt(reading.fiveReset)) → windowEnd=\(fmt(cageWindowEnd(id))) (active=\(active))")
            return true
        } catch {
            guard cageCurrent(generation), cageAccounts.contains(where: { $0.id == id }) else { return false }
            // Not attempted because Cage is down: the shared notice explains it; keep the account's last state.
            if case CageError.environment = error { return false }
            cageErrors[id] = "额度查询失败：\(error.localizedDescription)"
            log("CAGE REFRESH \(row.shortName) failed: \(error.localizedDescription)")
            return false
        }
    }

    // True when account commands may run again; asks Cage's status only while they are on hold.
    private func cageEnvironmentRecovered(_ generation: Int) async -> Bool {
        (try? await cageAccountCommand(generation) { () }) != nil
    }

    // Login expiry changes rarely: after a successful read an account is checked again only after
    // cageLoginCheckInterval. A failed read (a timeout, say) keeps the last known expiry on screen and
    // retries after cageLoginRetryInterval instead of waiting hours.
    private func checkCageLogin(_ row: CageAccount, generation: Int) async {
        let id = row.id
        if let next = cageLoginNextCheck[id], Date() < next { return }
        // Claimed before the await, so an overlapping round does not ask a second time.
        cageLoginNextCheck[id] = Date().addingTimeInterval(cageLoginCheckInterval)
        do {
            let deadline = try await cageAccountCommand(generation) { try await cage.loginExpiry(id) }
            guard cageCurrent(generation) else { return }
            cageLoginDeadlines[id] = deadline
            cageLoginNextCheck[id] = Date().addingTimeInterval(cageLoginCheckInterval)
        } catch {
            guard cageCurrent(generation) else { return }
            if case CageError.environment = error {
                cageLoginNextCheck[id] = nil   // not attempted: check again once Cage is back
            } else {
                cageLoginNextCheck[id] = Date().addingTimeInterval(cageLoginRetryInterval)
                log("CAGE LOGIN \(row.shortName) 登录有效期读取失败：\(error.localizedDescription) → 保留上次结果，约 \(Int(cageLoginRetryInterval / 60)) 分钟后重试")
            }
        }
    }

    func refreshCageAccounts(discoverOnly: Bool = false) async {
        guard claudeCageEnabled, !paused else { return }
        let generation = claudeGeneration
        if let running = cageRefreshTask {
            // The running round covers this request when this is only a discovery, or when that round read
            // every account: a full refresh, or a discovery that had nothing read yet. Right after launch the
            // minute discovery can start while the launch refresh is still reading Codex; v1.3.1 then read
            // every account twice.
            let readEveryAccount = await running.value
            guard cageCurrent(generation), !(readEveryAccount || discoverOnly) || cagePolledAt == nil else { return }
            await refreshCageAccounts(discoverOnly: discoverOnly)
            return
        }
        guard !acting else { return }
        cageLoading = true
        let task = Task { () -> Bool in
            let readEveryAccount = await readCageRoster(discoverOnly: discoverOnly, generation: generation)
            cageLoading = false
            cageRefreshTask = nil
            return readEveryAccount
        }
        cageRefreshTask = task
        _ = await task.value
    }

    // Full refresh reads every ready account. Discovery (every minute) only reads the account list
    // and the accounts that have not been read yet; failed ones wait for the backoff retry.
    // Returns whether this round read every ready account (always true for a full refresh).
    private func readCageRoster(discoverOnly: Bool, generation: Int) async -> Bool {
        var fullRead = !discoverOnly
        guard cageCurrent(generation) else { return fullRead }
        cagePolledAt = Date()
        defer { if cageCurrent(generation) { cageAnchorsSettled = true } }
        do {
            let rows = try await cage.accounts()
            guard cageCurrent(generation) else { return fullRead }
            applyCageRoster(rows)
            cageError = nil
            let ready = rows.filter(\.ready)
            if discoverOnly, cageEnvironmentNotice != nil {
                // Account commands are on hold: the minute-by-minute discovery asks only Cage's read-only
                // status, and reads every account as soon as Cage is ready instead of waiting for the backoff.
                guard await cageEnvironmentRecovered(generation), cageCurrent(generation) else { return fullRead }
                cancelRefreshRetry()
                fullRead = true
            } else if discoverOnly, !ready.isEmpty,
                      ready.allSatisfy({ cageUsage[$0.id] == nil && cageErrors[$0.id] == nil }) {
                // Nothing read yet (just launched or just switched to Cage): this discovery reads every
                // account anyway, so it is the full refresh.
                fullRead = true
            }
            if fullRead { cageUsageQuery = Date() }
            var failed = false
            for row in ready {
                guard cageCurrent(generation) else { return fullRead }
                if fullRead || (cageUsage[row.id] == nil && cageErrors[row.id] == nil) {
                    if !(await refreshCageUsage(row, generation: generation)) {
                        failed = true
                        guard cageCurrent(generation) else { return fullRead }
                        // Cage itself is down: leave the remaining accounts to the backoff retry.
                        if cageEnvironmentNotice != nil { break }
                        continue
                    }
                }
                guard cageCurrent(generation) else { return fullRead }
                await checkCageLogin(row, generation: generation)
                guard cageCurrent(generation) else { return fullRead }
                if cageEnvironmentNotice != nil { failed = true; break }
            }
            if failed { scheduleRefreshRetry("Cage 账号额度查询失败") }
            else if fullRead { refreshRetryFailures = 0 }
            return fullRead
        } catch {
            guard cageCurrent(generation) else { return fullRead }
            cageRosterLoaded = false
            cageError = error.localizedDescription
            log("CAGE 账号列表不可用：\(error.localizedDescription)")
            scheduleRefreshRetry("Cage 账号列表不可用")
        }
        return fullRead
    }

    // During startup or source changes the other providers need the first Cage anchors
    // before evaluating cross spacing. An unavailable Cage releases this gate.
    var awaitingCageAnchors: Bool {
        claudeCageEnabled && claudeAutoEnabled && crossKeepaliveEnabled &&
            !cageAnchorsSettled && cageError == nil
    }

    // Local maybeAct(): a pure local decision; the online confirmation happens in handleCageWindowClosed.
    func maybeActCage() {
        guard claudeAutoEnabled, !paused, !anyKeepaliveActing, !periodicRefreshing, !cageLoading,
              let row = cageCandidate, !crossYieldsPriority(.claude, cageAccount: row),
              crossAllowsFire(.claude, cageAccount: row) else { return }
        acting = true
        cageKeepaliveID = row.id
        let generation = claudeGeneration
        log("CAGE maybeAct \(row.shortName) → 确认并续窗 (windowEnd=\(fmt(cageWindowEnd(row.id))))")
        Task {
            defer { acting = false; cageKeepaliveID = nil }
            await handleCageWindowClosed(row, generation: generation)
        }
    }

    // Local handleWindowClosed(): read the latest usage first; an active window means the user
    // or an earlier keepalive already opened it. A failed read still proceeds, as locally.
    func handleCageWindowClosed(_ row: CageAccount, generation: Int) async {
        let id = row.id
        guard cageCurrent(generation), claudeAutoEnabled else { return }
        await refreshCageUsage(row, generation: generation)
        guard cageCurrent(generation), claudeAutoEnabled, cageAccounts.contains(where: { $0.id == id }) else { return }
        if cageEnvironmentNotice != nil {
            // Counts as an attempt so the next try waits for the retry interval instead of the next tick.
            cageHistory[id, default: CageHistory()].lastAttempt = Date()
            log("CAGE \(row.shortName) 到期但 Cage 环境未就绪 → 暂不续窗，约 \(Int(retryIntervalSec / 60)) 分钟后再试")
            return
        }
        if let end = cageWindowEnd(id), end.timeIntervalSince(Date()) > bufferSec {
            log("CAGE \(row.shortName) 窗口已（重新）激活 windowEnd=\(fmt(end)) util=\(pctStr(cageUsage[id]?.fivePct)) → 跳过续窗")
            return
        }
        if cageWeeklyBlocked(id) {
            let current = Date()
            cageHistory[id, default: CageHistory()].lastAttempt = current
            let reset = cageUsage[id]?.sevenReset
            let capped = min(current.addingTimeInterval(1800), (reset ?? .distantFuture).addingTimeInterval(60))
            cageWeeklyRecheckAt[id] = max(capped, current.addingTimeInterval(180))
            log("CAGE \(row.shortName) 窗口已关闭但周限 \(pctStr(cageUsage[id]?.sevenPct))（重置 \(fmt(reset))）→ 跳过续窗，\(fmt(cageWeeklyRecheckAt[id])) 复查")
            return
        }
        log("CAGE WINDOW CLOSED \(row.shortName)（windowEnd=\(fmt(cageWindowEnd(id))) rawReset=\(fmt(cageUsage[id]?.fiveReset)) util=\(pctStr(cageUsage[id]?.fivePct))）→ fire")
        await fireCage(row, generation: generation)
    }

    // Local fire(): one Haiku "Reply OK" in the account's environment, then the same read-back proof
    // as the direct path: the usage API shows a new window only after a delay.
    func fireCage(_ row: CageAccount, generation: Int) async {
        let id = row.id
        guard cageCurrent(generation), claudeAutoEnabled, !busyFiring, !codexActing, !antigravityActing,
              !crossYieldsPriority(.claude, cageAccount: row), crossAllowsFire(.claude, cageAccount: row) else { return }
        busyFiring = true
        defer { busyFiring = false }
        cageHistory[id, default: CageHistory()].lastAttempt = Date()
        let mins = Int(retryIntervalSec / 60)
        log("CAGE FIRE \(row.shortName) start: cage account run → claude -p 'Reply OK' (Haiku)")
        do {
            try await cageAccountCommand(generation) { try await cage.send(id) }
        } catch {
            guard cageCurrent(generation), cageAccounts.contains(where: { $0.id == id }) else { return }
            cageErrors[id] = "保活失败：\(error.localizedDescription)，约 \(mins) 分钟后重试"
            log("CAGE FIRE \(row.shortName) failed: \(error.localizedDescription) —— 窗口未续")
            return
        }
        for wait in cageConfirmDelays {
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard cageCurrent(generation) else { return }
            await refreshCageUsage(row, generation: generation)
            guard cageCurrent(generation), cageAccounts.contains(where: { $0.id == id }) else { return }
            if let end = cageWindowEnd(id), end > Date() {
                cageHistory[id, default: CageHistory()].lastFire = Date()
                log("CAGE FIRED \(row.shortName) → 新窗口 windowEnd=\(fmt(end))")
                return
            }
        }
        let waited = cageConfirmDelays.reduce(0, +)
        cageErrors[id] = "已发送，但 \(waited) 秒内未见新窗口，约 \(mins) 分钟后复查"
        log("CAGE FIRE \(row.shortName) 已发送但 \(waited)s 内未见新窗口（windowEnd=\(fmt(cageWindowEnd(id))) rawReset=\(fmt(cageUsage[id]?.fiveReset))）")
    }
}
