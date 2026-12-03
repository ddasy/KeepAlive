import Foundation

private final class TestCage: CageServing {
    var rows: [CageAccount] = []
    var usages: [String: UsageResponse] = [:]   // what each account's own Claude Code reports
    var failing: Set<String> = []
    var usageIDs: [String] = []
    var sent: [String] = []
    var loginIDs: [String] = []
    var environmentState = CageEnvironment(ready: true, reason: nil)
    var environmentChecks = 0
    var onUsage: ((String) async -> Void)?

    func accounts() async throws -> [CageAccount] { rows }

    func environment() async throws -> CageEnvironment {
        environmentChecks += 1
        return environmentState
    }

    func usage(_ id: String) async throws -> UsageResponse {
        usageIDs.append(id)
        await onUsage?(id)
        if failing.contains(id) { throw CageError.command("Cage 命令退出码 1") }
        guard let usage = usages[id] else { throw CageError.invalidUsage }
        return usage
    }

    func loginExpiry(_ id: String) async throws -> Date? {
        loginIDs.append(id)
        return nil
    }

    func send(_ id: String) async throws {
        if failing.contains(id) { throw CageError.command("Cage 命令退出码 1") }
        sent.append(id)
        usages[id] = Self.usage(end: Date().addingTimeInterval(18_000))
    }

    static func row(_ id: String, number: Int? = nil) -> CageAccount {
        CageAccount(id: id, number: number, name: id, label: nil, status: "ready")
    }

    static func usage(end: Date?, five: Double = 10, week: Double = 8,
                      weekReset: Date = Date().addingTimeInterval(90_000)) -> UsageResponse {
        UsageResponse(five_hour: .init(utilization: five, resets_at: iso(end)),
                      seven_day: .init(utilization: week, resets_at: iso(weekReset)),
                      seven_day_opus: nil, seven_day_sonnet: nil, limits: nil)
    }

    static func iso(_ date: Date?) -> String? {
        date.map {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: $0)
        }
    }
}

extension TestSuite {
    func testCage() async {
        testCageUsageParsing()
        await testCageAccounts()
        reset()
        await testCageEnvironmentGate()
        reset()
        await testCageClient()
    }

    // A failed Cage command makes the next account command ask Cage's status first; while Cage reports
    // its environment or network not ready, no account command runs at all.
    private func testCageEnvironmentGate() async {
        let cage = TestCage()
        let s = Store(preferences: defaults, monitoring: false, cage: cage)
        let future = Date().addingTimeInterval(3600)
        let a = TestCage.row("a", number: 1)
        let b = TestCage.row("b", number: 2)
        cage.rows = [a, b]
        cage.usages = ["a": TestCage.usage(end: future), "b": TestCage.usage(end: future)]
        s.selectClaudeSource(.cage)
        await s.refreshCageAccounts()
        check(cage.environmentChecks == 1 && cage.usageIDs == ["a", "b"] && !s.cageEnvironmentSuspect,
              "the first account command after selecting Cage checks Cage's status once")
        check(cage.loginIDs == ["a", "b"], "login expiry is read once per account")
        await s.refreshCageAccounts()
        check(cage.environmentChecks == 1 && cage.loginIDs == ["a", "b"] && cage.usageIDs.count == 4,
              "a healthy Cage is not rechecked and login expiry waits for its interval")

        // An account-specific failure: Cage is fine, so the other account is still read.
        cage.usageIDs.removeAll()
        cage.failing = ["a"]
        await s.refreshCageAccounts()
        check(cage.usageIDs == ["a", "b"] && cage.environmentChecks == 2 && s.cageEnvironmentNotice == nil
              && s.cageErrors["a"] != nil && s.cageErrors["b"] == nil,
              "after one failed command Cage's status is checked and the next account proceeds")

        // Cage itself is down: the round stops at the first failure and no further account command runs.
        s.cancelRefreshRetry()
        cage.usageIDs.removeAll()
        cage.environmentState = CageEnvironment(ready: false, reason: "Cage 外网尚未放行")
        await s.refreshCageAccounts()
        check(cage.usageIDs == ["a"] && s.cageEnvironmentNotice?.hasPrefix("Cage 外网尚未放行") == true
              && s.refreshRetryTask != nil, "an unhealthy Cage stops the round and leaves the rest to the retry")
        s.cancelRefreshRetry()
        cage.usageIDs.removeAll()
        cage.failing = []
        let checks = cage.environmentChecks
        await s.refreshCageAccounts()
        check(cage.usageIDs.isEmpty && cage.environmentChecks == checks + 1 && s.refreshRetryTask != nil,
              "while Cage is not ready only its read-only status is asked, no account command runs")
        s.cageHistory["b"]?.windowEnd = Date().addingTimeInterval(-600)
        s.cageHistory["b"]?.lastAttempt = nil
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent.isEmpty && s.cageHistory["b"]?.lastAttempt != nil && s.cageCandidate == nil,
              "an expired window is not renewed while Cage is down and waits for the retry interval")

        s.cancelRefreshRetry()
        let discoveryChecks = cage.environmentChecks
        await s.refreshCageAccounts(discoverOnly: true)
        check(cage.usageIDs.isEmpty && cage.environmentChecks == discoveryChecks + 1 && cage.loginIDs.count == 2,
              "while Cage is down the minute discovery asks only Cage's status")
        cage.environmentState = CageEnvironment(ready: true, reason: nil)
        await s.refreshCageAccounts(discoverOnly: true)
        check(cage.usageIDs == ["a", "b"] && s.cageEnvironmentNotice == nil && !s.cageEnvironmentSuspect
              && s.refreshRetryTask == nil && s.refreshRetryFailures == 0,
              "once Cage is ready the next discovery reads every account and drops the pending backoff")
        s.cageLoginCheckInterval = 0
        await s.refreshCageAccounts()
        check(cage.loginIDs.count == 4, "login expiry is read again after its interval")
        s.cancelRefreshRetry()
    }

    private func testCageUsageParsing() {
        func lines(_ objects: [[String: Any]]) -> Data {
            Data(objects.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
                .joined(separator: "\n").utf8)
        }
        func control(_ body: [String: Any], id: String = CageClient.usageRequestID) -> [String: Any] {
            ["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]]
        }
        func failure(_ data: Data) -> CageError? {
            do { _ = try CageClient.parseUsage(data); return nil } catch { return error as? CageError }
        }
        let report: [String: Any] = [
            "rate_limits_available": true,
            "session": ["total_cost_usd": 0, "model_usage": [String: Any]()],
            "rate_limits": ["five_hour": ["utilization": 3, "resets_at": "2026-12-04T02:09:59.577545+00:00"],
                            "seven_day": ["utilization": 5, "resets_at": NSNull()],
                            "limits": [["kind": "session", "is_active": false]]],
        ]
        let parsed = try? CageClient.parseUsage(lines([["type": "system"], control(report)]))
        check(parsed?.five_hour?.utilization == 3 && parseISO(parsed?.five_hour?.resets_at) != nil
              && parsed?.seven_day?.utilization == 5 && parsed?.seven_day?.resets_at == nil,
              "the CLI usage report decodes as the local /api/oauth/usage body")
        var unavailable = report
        unavailable["rate_limits_available"] = false
        check(failure(lines([control(unavailable)])) == .noSubscriptionUsage, "accounts without subscription limits are reported")
        check(failure(lines([["type": "assistant"], control(report)])) == .unexpectedInference,
              "a conversation in the usage stream is rejected")
        var billed = report
        billed["session"] = ["total_cost_usd": 0.01, "model_usage": ["haiku": ["inputTokens": 1]]]
        check(failure(lines([control(billed)])) == .unexpectedInference, "a billed usage query is rejected")
        check(failure(lines([control(report, id: "other")])) == .invalidUsage, "only this request's response counts")
        check(failure(Data()) == .invalidUsage, "an empty stream is not a reading")
    }

    private func testCageAccounts() async {
        defaults.set(["a", "b"], forKey: "cageDisabledAccounts") // Prior-version opt-outs no longer apply.
        // Cage's "window not started" marker (resets_at = 0) was once stored as a 1970 window end.
        defaults.set(try! JSONEncoder().encode(["z": CageHistory(windowEnd: Date(timeIntervalSince1970: 0))]),
                     forKey: "cageHistory")
        let cage = TestCage()
        let s = Store(preferences: defaults, monitoring: false, cage: cage)
        s.cageConfirmDelays = [0]
        check(s.cageHistory["z"] != nil && s.cageHistory["z"]?.windowEnd == nil, "legacy epoch anchors are discarded")
        let now = Date()
        let future = now.addingTimeInterval(3600)
        let past = now.addingTimeInterval(-120)
        func near(_ date: Date?, _ target: Date) -> Bool { date.map { abs($0.timeIntervalSince(target)) < 1.5 } ?? false }
        let a = TestCage.row("a", number: 1)
        let b = TestCage.row("b", number: 2)
        s.windowEnd = future
        s.fivePct = 77
        s.selectClaudeSource(.cage)
        check(s.menuUsagePercent == nil, "local quota is isolated when entering Cage")

        cage.rows = [a]
        cage.usages["a"] = TestCage.usage(end: future)
        await s.refreshCageAccounts()
        check(s.readyCageAccounts.map(\.id) == ["a"] && s.menuUsagePercent == 10 && cage.usageIDs == ["a"],
              "a full refresh reads each ready account's usage in its own environment")
        check(near(s.cageWindowEnd("a"), future) && !s.cageIsDue("a") && s.cageHistory["z"] == nil,
              "an active reading sets that account's window end; accounts gone from Cage are dropped")

        cage.usageIDs.removeAll()
        cage.rows.append(b)
        cage.usages["b"] = TestCage.usage(end: nil, five: 0)
        await s.refreshCageAccounts(discoverOnly: true)
        check(cage.usageIDs == ["b"], "discovery reads only accounts that have no reading yet")
        check(s.readyCageAccounts.map(\.id) == ["a", "b"], "all ready accounts join despite legacy opt-outs")
        check(s.cageWindowEnd("b") == nil && s.cageIsDue("b") && s.cageCandidate?.id == "b",
              "a successful reading without an active window is due, like the local bootstrap")

        // The local sticky windowEnd rule: a null or past reset never erases the tracked window.
        s.cageHistory["a"]?.windowEnd = past
        cage.usages["a"] = TestCage.usage(end: nil, five: 0)
        await s.refreshCageUsage(a, generation: s.claudeGeneration)
        check(near(s.cageWindowEnd("a"), past) && s.cageIsDue("a"), "a closed window stays anchored and is due after the buffer")
        cage.failing = ["a"]
        let read = await s.refreshCageUsage(a, generation: s.claudeGeneration)
        check(!read && s.cageErrors["a"] != nil && s.cageUsage["a"]?.fivePct == 0 && near(s.cageWindowEnd("a"), past),
              "a failed reading keeps the previous reading and anchor")
        cage.failing = []

        let restored = Store(preferences: defaults, monitoring: false, cage: cage)
        check(restored.claudeSource == .cage, "source survives restart")
        check(near(restored.cageHistory["a"]?.windowEnd, past) && near(restored.windowEnd, future),
              "window anchors persist by source and account")

        cage.usages["a"] = TestCage.usage(end: future)
        await s.refreshCageUsage(a, generation: s.claudeGeneration)
        s.crossKeepaliveEnabled = true
        s.crossIntervalMinutes = 120
        s.codexPrimaryReset = now.addingTimeInterval(4 * 3600)
        check(s.crossParticipants.count == 3 && s.crossWaitUntil(.claude) != nil, "each Cage account participates independently")
        s.antigravityAvailable = true
        s.antigravityAutoEnabled = true
        s.crossCentered = true
        check(s.crossParticipants.map(\.id) == [.cage("a"), .cage("b"), .provider(.codex), .provider(.antigravity)]
              && s.crossCenterMinutes == 75, "two Cage accounts, Codex and Antigravity target 75 minutes")
        s.claudeAutoEnabled = false
        check(s.crossParticipants.count == 2 && s.crossCenterMinutes == 150, "Claude master switch removes both accounts")
        s.claudeAutoEnabled = true
        s.codexAutoEnabled = false
        s.antigravityAutoEnabled = false
        let sameEnd = now.addingTimeInterval(-200)
        s.cageHistory["a"]?.windowEnd = sameEnd
        s.cageHistory["b", default: CageHistory()].windowEnd = sameEnd
        check(s.crossActive && s.crossCenterMinutes == 150 && s.cageCandidate?.id == "a"
              && s.crossYieldsPriority(.claude, cageAccount: b), "two simultaneous Cage expiries have one winner")
        s.cageHistory["a"]?.windowEnd = now.addingTimeInterval(18_000)
        check(s.crossWaitUntil(.claude, cageAccount: a) == nil && s.crossWaitUntil(.claude, cageAccount: b) != nil,
              "one Cage renewal defers its sibling but excludes its own start")
        s.codexAutoEnabled = true
        s.antigravityAutoEnabled = true
        let expected = CrossKeepalivePolicy.alignedNearest(now.addingTimeInterval(75 * 60), anchor: sameEnd)
        check(s.crossWaitUntil(.claude, cageAccount: b) == expected, "Claude sibling deadline uses four-way spacing and its own grid")
        check(s.cagePendingKeepalive(b) == .at(expected) && s.cagePendingKeepalive(a) == nil
              && s.pendingKeepaliveInfo(.at(expected)).hasPrefix("预计激活 "),
              "an expired Cage window shows its cross-keepalive activation time; an active one keeps its reset time")
        s.cageKeepaliveID = "b"
        check(s.cagePendingKeepalive(b) == .running, "the account being renewed shows keepalive in progress")
        s.cageKeepaliveID = nil
        cage.rows.append(TestCage.row("c", number: 3))
        s.applyCageRoster(cage.rows)
        check(s.crossCenterMinutes == 60, "new account immediately changes five-way center spacing")
        cage.usages["c"] = TestCage.usage(end: future, week: 100, weekReset: future)
        await s.refreshCageUsage(TestCage.row("c", number: 3), generation: s.claudeGeneration)
        check(s.keepaliveMembers.count == 5 && s.crossParticipants.count == 4 && s.crossCenterMinutes == 75
              && !s.crossParticipants.contains { $0.id == .cage("c") },
              "a Cage account with its weekly limit used up leaves cross keepalive on its own")
        cage.rows.removeLast()
        s.applyCageRoster(cage.rows)
        s.crossKeepaliveEnabled = false

        // Renewal runs the local sequence in b's own environment: read, send, read back.
        s.cageHistory["b"]?.windowEnd = past
        cage.usages["b"] = TestCage.usage(end: future)
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent.isEmpty && near(s.cageWindowEnd("b"), future), "a window opened in the meantime is not renewed")
        s.cageHistory["b"]?.windowEnd = past
        cage.usages["b"] = TestCage.usage(end: nil, week: 100, weekReset: future)
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent.isEmpty && s.cageWeeklyRecheckAt["b"] != nil && s.cageCandidate == nil,
              "a freshly read weekly limit prevents sending and defers the recheck")
        check(s.cageWeeklyBlocked("b") && s.cageDisplayAccount?.id == "a" && !s.weeklyFull(.claude) && s.menuUsagePercent == 10,
              "the menu bar represents Claude with an account whose weekly limit is not used up")
        s.cageWeeklyRecheckAt["b"] = nil
        s.cageHistory["b"]?.lastAttempt = nil
        cage.usages["b"] = TestCage.usage(end: nil, five: 0)
        cage.onUsage = { @MainActor _ in s.claudeAutoEnabled = false }
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent.isEmpty, "disabling Claude during the confirmation read prevents sending")
        s.claudeAutoEnabled = true
        cage.onUsage = { @MainActor _ in s.selectClaudeSource(.local) }
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent.isEmpty && s.menuUsagePercent == 77, "switching source during the read cancels sending and restores local quota")
        s.selectClaudeSource(.cage)
        cage.onUsage = nil
        await s.refreshCageAccounts()
        cage.usageIDs.removeAll()
        await s.handleCageWindowClosed(b, generation: s.claudeGeneration)
        check(cage.sent == ["b"] && cage.usageIDs == ["b", "b"], "only the target account is read, sent to and read back")
        check(s.cageHistory["b"]?.lastFire != nil && near(s.cageWindowEnd("b"), now.addingTimeInterval(18_000))
              && s.cageErrors["b"] == nil, "the read-back confirms the new window")
        check(s.lastFire == nil && near(s.windowEnd, future), "Cage renewal never writes local fire or window state")

        cage.rows.removeAll { $0.id == "b" }
        await s.refreshCageAccounts(discoverOnly: true)
        check(s.readyCageAccounts.map(\.id) == ["a"] && s.cageHistory["b"] == nil && s.cageUsage["b"] == nil,
              "removed accounts leave the scheduler")
        s.crossKeepaliveEnabled = true
        check(s.crossParticipants.count == 3 && s.crossCenterMinutes == 100, "removal recalculates the three remaining slots")
        s.selectClaudeSource(.local)
        s.selectClaudeSource(.cage)
        check(s.awaitingCageAnchors && s.anyKeepaliveActing, "other providers wait for the first Cage readings")
        await s.refreshCageAccounts()
        check(!s.awaitingCageAnchors, "the first Cage readings release the other providers")
    }
}
