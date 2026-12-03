import Foundation

extension TestSuite {
    // 三款 AI：排序、交叉居中/阈值、Antigravity 只保活 Gemini 组、菜单栏与设置迁移。
    func testThreeWay() {
        // —— 自动排序（三方） ——
        let soon = base.addingTimeInterval(1800), mid = base.addingTimeInterval(3600), later = base.addingTimeInterval(7200)
        func order(_ entries: [AIKind: AutomaticOrder.Entry], current: [AIKind] = AIKind.allCases) -> [AIKind] {
            AutomaticOrder.order(current: current, now: base, entries: entries)
        }
        check(order([.claude: .init(end: later, used: 10), .codex: .init(end: mid, used: 10),
                     .antigravity: .init(end: soon, used: 10)]) == [.antigravity, .codex, .claude],
              "three-way order follows earliest deadlines")
        check(order([.claude: .init(end: soon, used: 100), .codex: .init(end: later, used: 10),
                     .antigravity: .init(end: mid, used: 20)]) == [.antigravity, .codex, .claude],
              "exhausted AI drops below available ones")
        check(order([:], current: [.codex, .antigravity, .claude]) == [.codex, .antigravity, .claude],
              "no data keeps the current order")
        check(AutomaticOrder.temporaryDeadline(now: base, ends: [later, nil, mid]) == mid, "temporary deadline uses earliest window of all")

        // —— 交叉策略参数 ——
        check(CrossKeepalivePolicy.centerSpacingMinutes(participants: 2) == 150, "two AIs center at 150 minutes")
        check(CrossKeepalivePolicy.centerSpacingMinutes(participants: 3) == 100, "three AIs center at 100 minutes")
        check(CrossKeepalivePolicy.maxMinutes(participants: 3) == 95, "three AIs cap the threshold at 95 minutes")
        check(CrossKeepalivePolicy.minutes(120, participants: 3) == 95, "saved threshold clamps for three AIs")
        check(CrossKeepalivePolicy.firstDue([(.claude, later), (.codex, mid), (.antigravity, soon)]) == .antigravity,
              "earliest expiry goes first among three")
        check(CrossKeepalivePolicy.firstDue([(.codex, mid), (.antigravity, nil)]) == .codex,
              "unknown expiry falls back to fixed order")

        // —— 设置迁移 ——
        check(MenuControl.restoredVisible(saved: ["claude", "cross"], known: nil) == ["claude", "cross", "antigravity"],
              "old saved controls gain the new Antigravity control")
        check(MenuControl.restoredVisible(saved: ["claude"], known: MenuControl.allCases.map(\.rawValue)) == ["claude"],
              "a hidden known control stays hidden")
        check(AIKind.normalizedOrder(["codex", "bogus", "codex", "claude"]) == [.codex, .claude, .antigravity],
              "saved order is deduplicated and completed")
        defaults.set(true, forKey: "codexFirst")
        let legacy = Store(preferences: defaults, monitoring: false)
        check(legacy.aiOrder == [.codex, .claude, .antigravity] && legacy.codexFirst, "legacy codexFirst migrates to aiOrder")
        reset()

        // —— Antigravity：只有 Gemini 组参与保活 ——
        let s = Store(preferences: defaults, monitoring: false)
        let current = Date()
        func usage(geminiReset: Date?, geminiUsed: Double, claudeReset: Date?, geminiWeekly: Double = 10) -> String {
            func iso(_ d: Date?) -> String {
                guard let d else { return "1970-01-01T00:00:00Z" }
                let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
            }
            return """
            {"status":"SUCCESS","command":{"data":{"groups":[
              {"name":"Gemini Models","buckets":[
                {"id":"gemini-weekly","window":"weekly","remaining_fraction":\(1 - geminiWeekly / 100),"reset_time":"\(iso(current.addingTimeInterval(86400)))"},
                {"id":"gemini-5h","window":"5h","remaining_fraction":\(1 - geminiUsed / 100),"reset_time":"\(iso(geminiReset))"}]},
              {"name":"Claude and GPT models","buckets":[
                {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"\(iso(claudeReset))"}]}]}}}
            """
        }
        s.applyAntigravityResult(output: usage(geminiReset: current.addingTimeInterval(3600), geminiUsed: 30, claudeReset: nil),
                                 code: 0, timedOut: false)
        check(!s.antigravityIsDue && !s.antigravityWindowClosed, "unstarted Claude group does not make Antigravity due")
        check(s.antigravityGroupsNeedingWindow(buffer: 0).isEmpty, "Claude group is never fired")
        check(s.antigravityWindowEnd == s.antigravityQuotas.first { $0.id == "gemini-5h" }?.resetsAt, "countdown follows Gemini")
        check(abs((s.antigravityFiveHourUsed ?? 0) - 30) < 0.01, "menu fill follows Gemini 5h usage")
        s.applyAntigravityResult(output: usage(geminiReset: nil, geminiUsed: 0, claudeReset: nil), code: 0, timedOut: false)
        check(s.antigravityIsDue && s.antigravityGroupsNeedingWindow(buffer: 0) == ["Gemini"], "unstarted Gemini window is due")
        s.applyAntigravityResult(output: usage(geminiReset: current.addingTimeInterval(-120), geminiUsed: 50, claudeReset: nil),
                                 code: 0, timedOut: false)
        check(s.antigravityIsDue && s.antigravityFiveHourUsed == 0, "expired Gemini window is due and shows empty")
        s.applyAntigravityResult(output: usage(geminiReset: nil, geminiUsed: 0, claudeReset: nil, geminiWeekly: 100),
                                 code: 0, timedOut: false)
        check(s.antigravityWeeklyBlocked && !s.antigravityIsDue, "Gemini weekly limit blocks keepalive")
        check(s.antigravityFiveHourUsed == 100, "a used-up Gemini weekly limit fills its 5h bar until the weekly reset")

        // —— 三方交叉：居中按 100 分钟、以最近开窗的那一款为参照 ——
        s.antigravityAvailable = true
        s.paused = false
        s.claudeAutoEnabled = true
        s.codexAutoEnabled = true
        s.antigravityAutoEnabled = true
        s.crossKeepaliveEnabled = true
        s.crossCentered = true
        s.windowEnd = current.addingTimeInterval(3 * 3600)            // Claude 起点 2h 前
        s.codexPrimaryReset = current.addingTimeInterval(4 * 3600)    // Codex 起点 1h 前（最近）
        s.lastFire = nil; s.codexLastFire = nil; s.antigravityLastFire = nil
        s.antigravityCrossWindowEnd = nil
        // Gemini 周限仍是 100%：Antigravity 不计入交叉保活，Claude 与 Codex 按两方居中。
        check(s.antigravityWeeklyBlocked && s.keepaliveMembers.count == 3
              && s.crossParticipants.map(\.id) == [.provider(.claude), .provider(.codex)]
              && s.crossCenterMinutes == 150 && s.crossWaitUntil(.antigravity) == nil,
              "a provider whose weekly limit is used up leaves cross keepalive")
        check(s.antigravityPendingKeepalive(s.antigravityQuotas.first { $0.id == "gemini-5h" }!) == .at(s.now),
              "an unstarted Gemini window shows an expected activation time instead of a reset placeholder")
        s.applyAntigravityResult(output: usage(geminiReset: current.addingTimeInterval(3600), geminiUsed: 30, claudeReset: nil),
                                 code: 0, timedOut: false)
        s.antigravityCrossWindowEnd = nil
        check(s.crossParticipants.map(\.id) == AIKind.allCases.map(CrossParticipant.ID.provider) && s.crossCenterMinutes == 100, "three participants center at 100 minutes")
        check(s.antigravityPendingKeepalive(s.antigravityQuotas.first { $0.id == "gemini-5h" }!) == nil
              && s.antigravityPendingKeepalive(s.antigravityQuotas.first { $0.id == "3p-5h" }!) == nil,
              "an active Gemini window and the display-only Claude group keep their reset text")
        let wait = s.crossWaitUntil(.antigravity)!
        check(abs(wait.timeIntervalSince(current.addingTimeInterval(40 * 60))) < 2,
              "Antigravity waits 100 minutes after the most recent other window start")
        s.crossCentered = false
        s.crossIntervalMinutes = 120
        check(s.effectiveCrossIntervalMinutes == 95 && s.crossIntervalMinutes == 120,
              "threshold above the three-way cap applies as 95 without changing the saved value")
        s.antigravityAutoEnabled = false
        check(s.crossWaitUntil(.antigravity) == nil && s.effectiveCrossIntervalMinutes == 120,
              "disabling Antigravity restores two-way behavior")
        s.antigravityAutoEnabled = true
        s.antigravityCrossWindowEnd = current.addingTimeInterval(2 * 3600)   // 起点 3h 前
        s.crossCentered = true
        check(s.crossStatus == "当前实际间隔：Antigravity→Claude 1h 0m，Claude→Codex 1h 0m",
              "three-way status lists consecutive gaps")
        s.crossKeepaliveEnabled = false

        // —— 排序与菜单栏：Antigravity 排第一 ——
        s.automaticSorting = false
        s.aiOrder = [.antigravity, .claude, .codex]
        s.applyAntigravityResult(output: usage(geminiReset: current.addingTimeInterval(1800), geminiUsed: 40, claudeReset: nil),
                                 code: 0, timedOut: false)
        s.now = current
        check(s.displayedFirst == .antigravity && abs((s.menuUsagePercent ?? 0) - 40) < 0.01, "Antigravity first drives the menu fill")
        check(s.menuTitle == "29m" || s.menuTitle == "30m", "Antigravity first drives the menu countdown")
        s.moveDisplayed(.antigravity, up: false)
        check(s.aiOrder == [.claude, .antigravity, .codex], "manual move swaps one step")
        s.moveDisplayed(.codex, up: true)
        check(s.aiOrder == [.claude, .codex, .antigravity], "moving the last item up")
        s.antigravityAvailable = false
        check(s.displayedOrder == [.claude, .codex], "Antigravity hides without agy")
    }
}
