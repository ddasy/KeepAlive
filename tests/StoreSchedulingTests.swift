import Foundation

extension TestSuite {
    func testStoreScheduling() {
        let s = Store(preferences: defaults, monitoring: false)
        // Claude 用量定时查询与保活、交叉保活无关：只有一个 Claude、什么保活都不开也照常查。
        s.paused = false
        s.claudeAutoEnabled = false
        s.codexAutoEnabled = false
        s.crossKeepaliveEnabled = false
        check(s.claudeUsagePollEnabled, "Claude usage is polled without any keepalive")
        s.paused = true
        check(!s.claudeUsagePollEnabled, "pausing stops the periodic Claude usage poll")
        s.paused = false
        s.refreshRetryTask = Task {}
        check(!s.claudeUsagePollEnabled, "a failure or 429 leaves the next query to the pending exponential backoff")
        s.cancelRefreshRetry()
        check(s.claudeUsagePollEnabled, "the periodic poll resumes once no retry is pending")
        s.codexAutoEnabled = true
        s.periodicRefreshing = true
        check(!s.keepaliveWaitsForPoll, "without cross keepalive a Claude poll does not hold back Codex or Antigravity")
        s.periodicRefreshing = false
        check(!s.codexFirst, "fresh install keeps Claude first")
        check(!s.crossCentered, "fresh install keeps threshold mode")
        s.codexFirst = true
        check(Store(preferences: defaults, monitoring: false).codexFirst, "Codex-first order survives restart")
        s.codexFirst = false
        check(!Store(preferences: defaults, monitoring: false).codexFirst, "Claude-first order survives restart")
        s.paused = false
        s.claudeAutoEnabled = true
        s.codexAutoEnabled = true
        s.crossKeepaliveEnabled = true
        s.crossIntervalMinutes = 120
        let current = Date()
        s.windowEnd = current.addingTimeInterval(4 * 3600) // Claude started one hour ago
        s.periodicRefreshing = true
        check(s.crossActive && s.keepaliveWaitsForPoll, "in cross mode keepalive waits for the running Claude poll")
        s.periodicRefreshing = false
        s.codexWindowClosed = true
        check(s.crossWaitUntil(.codex) != nil, "Codex defers against Claude server window")
        check(s.crossWaitUntil(.claude) == nil, "first side has no counterpart anchor")
        s.crossCentered = true
        let centeredDeadline = s.crossWaitUntil(.codex)!
        check(abs(centeredDeadline.timeIntervalSince(current.addingTimeInterval(90 * 60))) < 1,
              "centered scheduling targets 150 minutes from the other window start")
        s.crossCentered = false
        s.windowEnd = current.addingTimeInterval(2 * 3600)
        check(s.crossWaitUntil(.codex) == nil, "three-hour gap allowed")
        s.windowEnd = current.addingTimeInterval(4.5 * 3600)
        check(s.crossWaitUntil(.codex)! > current.addingTimeInterval(5300), "manual new window recalculates deadline")
        s.crossIntervalMinutes = 30
        check(s.crossWaitUntil(.codex)! < current.addingTimeInterval(2), "threshold change recalculates deadline")
        s.crossIntervalMinutes = 120
        s.codexAutoEnabled = false
        check(s.crossWaitUntil(.codex) == nil, "one side disabled restores independent mode")
        s.codexAutoEnabled = true
        s.paused = true
        check(s.crossWaitUntil(.codex) == nil, "pause disables cross scheduling")
        s.paused = false
        s.crossKeepaliveEnabled = false
        check(s.crossWaitUntil(.codex) == nil, "feature off preserves old behavior")
        s.crossKeepaliveEnabled = true
        s.codexPrimaryReset = current.addingTimeInterval(4 * 3600)
        s.codexPrimaryReset = nil
        check(s.crossWaitUntil(.claude) != nil, "closed/unknown snapshot retains confirmed anchor")
        let restored = Store(preferences: defaults, monitoring: false)
        check(restored.crossKeepaliveEnabled && restored.crossIntervalMinutes == 120, "settings persist")
        check(restored.crossWaitUntil(.claude) != nil, "Codex anchor survives restart")
        check(restored.crossWaitUntil(.codex) != nil, "Claude anchor survives restart")
        s.crossCentered = true
        let centeredRestored = Store(preferences: defaults, monitoring: false)
        check(centeredRestored.crossCentered && centeredRestored.crossIntervalMinutes == 120,
              "centered mode persists without changing the saved minute threshold")
        s.crossCentered = false
        let statusStore = Store(preferences: defaults, monitoring: false)
        statusStore.paused = false
        statusStore.claudeAutoEnabled = true
        statusStore.codexAutoEnabled = true
        statusStore.crossKeepaliveEnabled = true
        statusStore.windowEnd = current.addingTimeInterval(4 * 3600)
        statusStore.codexPrimaryReset = current.addingTimeInterval(3 * 3600)
        check(statusStore.crossStatus == "当前实际间隔：1h 0m", "status shows actual window-start gap")
        s.windowEnd = current.addingTimeInterval(-7200)
        s.codexPrimaryReset = current.addingTimeInterval(100)
        s.codexPrimaryReset = current.addingTimeInterval(-3600)
        s.codexWindowClosed = true
        check(!s.crossYieldsPriority(.claude), "overdue earlier Claude has priority")
        check(s.crossYieldsPriority(.codex), "overdue later Codex yields")
        s.codexPrimaryReset = current.addingTimeInterval(-10800)
        check(s.crossYieldsPriority(.claude), "overdue earlier Codex has priority")
        check(!s.crossYieldsPriority(.codex), "earlier Codex proceeds")
        s.codexPrimaryReset = current.addingTimeInterval(-3600)
        s.sevenPct = 100
        s.sevenReset = current.addingTimeInterval(86400)
        check(!s.crossYieldsPriority(.codex), "weekly-blocked counterpart cannot starve Codex")
        let gate = Store(preferences: defaults, monitoring: false)
        gate.crossKeepaliveEnabled = true
        gate.codexAutoEnabled = true
        gate.antigravityAvailable = true
        gate.antigravityAutoEnabled = true
        check(gate.awaitingCrossUsage && gate.anyKeepaliveActing, "keepalive waits for the first Codex reading after launch")
        gate.codexUsageReadOnce = true
        check(gate.awaitingCrossUsage, "keepalive waits for the first Antigravity reading after launch")
        gate.applyAntigravityResult(output: "", code: 1, timedOut: false)
        check(!gate.awaitingCrossUsage, "a failed first reading also releases the gate")
        gate.antigravityAutoEnabled = false
        gate.codexAutoEnabled = false
        check(s.crossParticipants.map(\.id) == [.provider(.codex)] && !s.crossActive && s.crossWaitUntil(.codex) == nil,
              "Claude with its weekly limit used up leaves cross keepalive until the weekly reset")
        s.sevenPct = 0
        s.lastFire = current // newly successful CLI fire, server snapshot not yet updated
        check(s.crossWaitUntil(.codex) != nil, "new successful fire supersedes obsolete window")
        // 模拟八次续窗，验证延后不会让每轮互相推迟或挤回同一时间。
        var ends = [base, base.addingTimeInterval(3600)]
        var starts = ends.map { $0.addingTimeInterval(-18000) }
        var previous: Date?
        for _ in 0..<8 {
            let side = ends[0] <= ends[1] ? 0 : 1
            let due = ends[side]
            let sent = CrossKeepalivePolicy.deferredUntil(now: due, otherStart: starts[1-side], minutes: 120) ?? due
            if let previous { check(sent.timeIntervalSince(previous) > 7200, "successive renewals stay separated") }
            check(sent.timeIntervalSince(due) <= 3601, "no accumulating delay across cycles")
            starts[side] = sent
            ends[side] = sent.addingTimeInterval(18000)
            previous = sent
        }

        // Codex wham/usage 瞬断回退本地 rollout：不得用更旧的 rollout 覆盖内存里较新的周限 100% 状态。
        let codex = Store(preferences: defaults, monitoring: false)
        codex.paused = false
        codex.codexAutoEnabled = true
        codex.codexAvailable = true
        codex.codexWindowClosed = true
        codex.codexSnapshotAt = current
        codex.codexWeeklyUsed = 100
        codex.codexWeeklyReset = current.addingTimeInterval(48 * 3600)
        codex.codexLastFireFailed = true
        codex.codexLastFireResult = "Codex 保活失败：The network connection was lost."
        let olderTS = ISO8601DateFormatter().string(from: current.addingTimeInterval(-7 * 86400))
        let olderLine = """
        {"timestamp":"\(olderTS)","payload":{"rate_limits":{"plan_type":"plus","primary":{"used_percent":14.0,"window_minutes":300,"resets_at":\(Int(current.addingTimeInterval(-6 * 86400).timeIntervalSince1970))},"secondary":{"used_percent":49.0,"window_minutes":10080,"resets_at":\(Int(current.addingTimeInterval(-3 * 86400).timeIntervalSince1970))}}}}
        """
        codex.applyCodexRolloutOutput(olderLine, now: current)
        check(codex.codexWeeklyUsed == 100 && codex.codexWeeklyBlocked,
              "older rollout snapshot must not overwrite newer remote weekly-blocked state")
        check(codex.codexWindowClosed && codex.codexAvailable,
              "older rollout snapshot must not clear codexWindowClosed or codexAvailable")
        codex.applyCodexRolloutOutput("", now: current)
        check(codex.codexAvailable && codex.codexWeeklyBlocked,
              "empty rollout output must not wipe an existing fresher Codex snapshot")
        codex.maybeActCodex()
        check(!codex.codexLastFireFailed && codex.codexLastFireResult.isEmpty,
              "weekly-blocked maybeActCodex clears stale Codex fire failure banner")

        // 更新的 rollout 快照（晚于 codexSnapshotAt）仍正常覆盖。
        let newerTS = ISO8601DateFormatter().string(from: current.addingTimeInterval(60))
        let newerReset = Int(current.addingTimeInterval(3 * 86400).timeIntervalSince1970)
        let newerLine = """
        {"timestamp":"\(newerTS)","payload":{"rate_limits":{"plan_type":"plus","secondary":{"used_percent":35.0,"window_minutes":10080,"resets_at":\(newerReset)}}}}
        """
        codex.applyCodexRolloutOutput(newerLine, now: current.addingTimeInterval(60))
        check(codex.codexWeeklyUsed == 35.0 && !codex.codexWindowClosed,
              "newer rollout snapshot still updates Codex usage state")

        // Pro 套餐只有周窗口，且放在 primary_window：按窗口长度归类，保活锚定周窗口。
        func wham(_ json: String) -> CodexWhamUsage.RateLimit {
            try! JSONDecoder().decode(CodexWhamUsage.self, from: Data(json.utf8)).rate_limit!
        }
        let weekReset = current.addingTimeInterval(5 * 86400).timeIntervalSince1970
        let pro = Store(preferences: defaults, monitoring: false)
        pro.applyCodexWhamUsage(wham("""
        {"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":29,"limit_window_seconds":604800,"reset_after_seconds":432000,"reset_at":\(weekReset)},"secondary_window":null}}
        """), plan: "pro", now: current)
        check(!pro.codexHasFiveHour, "weekly-only wham usage marks Codex as having no 5h window")
        check(pro.codexWeeklyUsed == 29 && pro.codexWeeklyReset?.timeIntervalSince1970 == weekReset,
              "weekly-only primary_window is shown as the weekly limit")
        check(pro.codexPrimaryReset?.timeIntervalSince1970 == weekReset && !pro.codexWindowClosed,
              "weekly-only keepalive anchors the weekly window")
        check(defaults.object(forKey: "codexHasFiveHour") as? Bool == false, "codexHasFiveHour persists")

        // 周窗口空闲（reset_after == 窗口长度）→ 窗口关着、该开火，不显示滚动的重置时间。
        pro.applyCodexWhamUsage(wham("""
        {"rate_limit":{"primary_window":{"used_percent":0,"limit_window_seconds":604800,"reset_after_seconds":604800,"reset_at":\(weekReset)}}}
        """), plan: "pro", now: current)
        check(pro.codexWindowClosed && pro.codexPrimaryReset == nil && pro.codexWeeklyReset == nil,
              "idle weekly-only window is reported closed without a rolling reset")

        // 离线回退：已知没有 5h 窗口时，不再用“上次保活 + 5h”伪造 5 小时倒计时。
        pro.codexSnapshotAt = nil
        pro.codexLastFire = current.addingTimeInterval(-3600)
        let proTS = ISO8601DateFormatter().string(from: current)
        pro.applyCodexRolloutOutput("""
        {"timestamp":"\(proTS)","payload":{"rate_limits":{"plan_type":"pro","primary":{"used_percent":31.0,"window_minutes":10080,"resets_at":\(Int(weekReset))},"secondary":null}}}
        """, now: current)
        check(!pro.codexHasFiveHour && pro.codexWeeklyUsed == 31
              && pro.codexPrimaryReset.map { Int($0.timeIntervalSince1970) } == Int(weekReset),
              "weekly-only rollout keeps the weekly window instead of lastFire + 5h")

        // 5h + 周的套餐：槽位顺序反过来也按窗口长度归类。
        let plus = Store(preferences: defaults, monitoring: false)
        let fiveReset = current.addingTimeInterval(3600).timeIntervalSince1970
        plus.applyCodexWhamUsage(wham("""
        {"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_after_seconds":400000,"reset_at":\(weekReset)},"secondary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_after_seconds":3600,"reset_at":\(fiveReset)}}}
        """), plan: "plus", now: current)
        check(plus.codexHasFiveHour && plus.codexPrimaryUsed == 12 && plus.codexWeeklyUsed == 40
              && plus.codexPrimaryReset?.timeIntervalSince1970 == fiveReset,
              "5h and weekly windows are classified by length, not slot")
        defaults.removeObject(forKey: "codexHasFiveHour")
    }
}
