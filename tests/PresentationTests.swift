import Foundation
import AppKit

extension TestSuite {
    // 窗口到期后，5 小时行用“预计激活时间”代替「重置 —」，时刻与实际发送条件一致。
    func testPendingKeepalive() {
        let s = Store(preferences: defaults, monitoring: false)
        let current = Date()
        s.now = current
        s.paused = false
        s.claudeAutoEnabled = true
        s.crossKeepaliveEnabled = false
        check(s.claudePendingKeepalive == nil, "before the first reading the reset placeholder stays")
        s.lastRefresh = current
        s.windowEnd = current.addingTimeInterval(3600)
        s.fiveReset = current.addingTimeInterval(3600)
        check(s.claudePendingKeepalive == nil, "an active window keeps its reset time")
        let ended = current.addingTimeInterval(-60)
        s.windowEnd = ended
        s.fiveReset = nil
        let afterBuffer = ended.addingTimeInterval(s.bufferSec)
        check(s.claudePendingKeepalive == .at(afterBuffer)
              && s.pendingKeepaliveInfo(.at(afterBuffer)) == "预计激活：即将开始保活",
              "a just-expired window activates after the 90-second buffer")
        s.lastAttempt = current
        let retry = current.addingTimeInterval(s.retryIntervalSec)
        check(s.claudePendingKeepalive == .at(retry) && s.pendingKeepaliveInfo(.at(retry)).hasPrefix("预计激活 ")
              && s.pendingKeepaliveInfo(.at(retry)).hasSuffix("（剩余时间 3m）"),
              "a recent attempt moves the expected activation to the retry time")
        s.lastAttempt = nil
        s.paused = true
        check(s.claudePendingKeepalive == .paused, "paused keepalive is stated instead of a time")
        s.paused = false
        s.claudeAutoEnabled = false
        check(s.claudePendingKeepalive == .off && s.pendingKeepaliveInfo(.off) == "当前无活动窗口（未开启自动保活）",
              "disabled keepalive is stated instead of a time")
        s.codexAutoEnabled = true
        s.codexWindowClosed = true
        check(s.codexPendingKeepalive == .at(current), "a closed Codex window is about to be activated")
        s.codexWindowClosed = false
        s.codexPrimaryReset = current.addingTimeInterval(600)
        check(s.codexPendingKeepalive == nil, "an active Codex window keeps its reset time")
    }

    func testPresentation() {
        let image = MenuBarCountdown.label(icon: nil, iconKey: "test", title: "2h00m", clock: "14:08", percent: 50)!
        let same = MenuBarCountdown.label(icon: nil, iconKey: "test", title: "2h00m", clock: "14:08", percent: 50)!
        check(image === same, "unchanged menu label reuses cache")
        let faded = MenuBarCountdown.label(icon: nil, iconKey: "test", title: "2h00m", clock: "14:08", percent: 50, fillOpacity: 0.4)!
        check(image !== faded && image.size == faded.size, "fill depth invalidates cache without changing layout")
        let track = MenuBarCountdown.label(icon: nil, iconKey: "test", title: "2h00m", clock: "14:08", percent: 50, fillOpacity: 0.4, trackOpacity: 0.6)!
        check(faded !== track, "track depth independently invalidates cache")
        check(track.tiffRepresentation != nil, "configured menu label renders successfully")
        let nextMinute = MenuBarCountdown.label(icon: nil, iconKey: "test", title: "2h00m", clock: "14:09", percent: 50)!
        check(nextMinute !== image && nextMinute.size == image.size, "clock minute changes invalidate cache without width jitter")
        for title in ["", "⏸", "⚠︎", "⚠︎ ↔ 5h59m", "now", "–"] {
            let label = MenuBarCountdown.label(icon: MenuBarArtwork.codex, iconKey: "codex", title: title, clock: "00:00", timeZoneLabel: "UTC+8", percent: 50)!
            check(label.size.height == 22 && label.tiffRepresentation != nil, "compact label renders state \(title)")
            check(label.accessibilityDescription?.contains("UTC+8 00:00") == true, "clock remains accessible in state \(title)")
        }
        let s = Store(preferences: defaults, monitoring: false)
        let soon = base.addingTimeInterval(3600)
        let later = base.addingTimeInterval(7200)
        func order(_ cEnd: Date?, _ cUsed: Double?, _ xEnd: Date?, _ xUsed: Double?, current: Bool = false) -> Bool {
            AutomaticOrder.codexFirst(current: current, now: base,
                claudeEnd: cEnd, claudeUsed: cUsed, codexEnd: xEnd, codexUsed: xUsed)
        }
        check(order(later, 20, soon, 40), "earlier Codex deadline wins")
        check(!order(soon, 20, later, 40, current: true), "earlier Claude deadline wins")
        check(order(soon, 100, later, 40), "available Codex overrides exhausted earlier Claude")
        check(!order(later, 20, soon, 100, current: true), "available Claude overrides exhausted earlier Codex")
        check(order(soon, 100, nil, 0), "idle available Codex replaces exhausted Claude")
        check(order(soon, 100, later, 100, current: true), "both exhausted preserve order")
        check(order(soon, 20, soon, 40, current: true), "equal deadlines preserve order")
        check(!order(nil, nil, nil, nil), "missing data preserves order")
        check(!order(base.addingTimeInterval(18000), 20, base.addingTimeInterval(18001), 40, current: true), "five-hour eligibility boundary")
        check(order(later, 100, base.addingTimeInterval(-1), 100), "expired Codex exhaustion no longer blocks switching")
        check(!s.automaticSorting, "automatic sorting defaults off")
        s.now = base
        s.fiveReset = later
        s.fivePct = 10
        s.codexPrimaryReset = soon
        s.codexPrimaryUsed = 30
        s.automaticSorting = true
        check(s.displayedCodexFirst, "store applies automatic order")
        check(Store(preferences: defaults, monitoring: false).automaticSorting, "automatic sorting preference persists")
        s.codexPrimaryUsed = 100
        check(!s.displayedCodexFirst, "usage update immediately changes displayed order")
        s.codexPrimaryUsed = 30
        s.codexWeeklyUsed = 100
        s.codexWeeklyReset = base.addingTimeInterval(86400)
        check(!s.displayedCodexFirst && s.weeklyFull(.codex), "a used-up weekly limit sorts Codex behind Claude")
        s.codexWeeklyUsed = nil
        s.codexWeeklyReset = nil
        s.codexPrimaryUsed = 100
        s.automaticSorting = false
        check(!s.displayedCodexFirst, "disabling automatic sorting restores manual order")
        s.paused = false
        s.hideCountdown = false
        s.crossKeepaliveEnabled = false
        s.windowEnd = later
        s.codexPrimaryReset = base.addingTimeInterval(21 * 60)
        s.codexPrimaryUsed = 30
        s.automaticSorting = true
        check(s.menuTitle == "21m", "automatic Codex promotion shows its 21-minute countdown")
        s.codexPrimaryUsed = 100
        check(s.menuTitle == "2h00m", "exhausted Codex switches countdown back to Claude")
        s.automaticSorting = false
        s.codexFirst = true
        check(s.menuTitle == "21m", "manual Codex promotion also switches countdown")
        s.codexPrimaryReset = nil
        check(s.menuTitle == "–", "missing Codex window does not display Claude countdown")
        s.codexWindowClosed = true
        check(s.menuTitle == "now", "closed Codex window shows now")
        check(s.menuUsagePercent == 100, "closed Codex window still fills like its card")
        s.codexWindowClosed = false
        s.codexPrimaryReset = base.addingTimeInterval(21 * 60)
        check(s.menuUsagePercent == 100, "Codex countdown fills with the Codex 5h usage")
        s.codexPrimaryReset = base.addingTimeInterval(-1)
        check(s.menuUsagePercent == 0, "expired Codex snapshot fills nothing")
        s.codexPrimaryReset = base.addingTimeInterval(21 * 60)
        s.codexPrimaryUsed = nil
        check(s.menuUsagePercent == nil, "missing Codex usage leaves the countdown unfilled")
        s.codexWeeklyUsed = 100
        s.codexWeeklyReset = base.addingTimeInterval(86400)
        check(s.menuUsagePercent == 100, "a used-up Codex weekly limit fills the 5h bar even without 5h data")
        s.codexWeeklyUsed = nil
        s.codexWeeklyReset = nil
        s.codexFirst = false
        s.fivePct = 42
        check(s.menuUsagePercent == 42, "Claude countdown fills with the Claude 5h usage")
        s.sevenPct = 100
        s.sevenReset = base.addingTimeInterval(86400)
        check(s.menuUsagePercent == 100 && s.weeklyFull(.claude), "a used-up Claude weekly limit fills the 5h bar")
        s.sevenReset = base.addingTimeInterval(-1)
        check(s.menuUsagePercent == 42 && !s.weeklyFull(.claude), "the real 5h usage returns after the weekly reset")
        s.sevenPct = nil
        s.sevenReset = nil
        check(UsageSeverity.of(69.9) == .normal && UsageSeverity.of(70) == .warning
              && UsageSeverity.of(89.9) == .warning && UsageSeverity.of(90) == .critical
              && UsageSeverity.of(nil) == .unknown, "fill colour thresholds match the usage bars")
        s.fivePct = 10
        s.codexFirst = true                     // 复原 codex 置顶 + 窗口已关，后面的 ⚠︎ 断言依赖这个状态
        s.codexPrimaryUsed = 100
        s.codexPrimaryReset = nil
        s.codexWindowClosed = true
        s.hideCountdown = true
        check(s.menuTitle.isEmpty, "hidden countdown remains hidden with Codex first")
        s.paused = true
        check(s.menuTitle == "⏸", "pause indicator remains visible")
        s.claudeLoginExpiresAt = base.addingTimeInterval(LoginExpiry.warningInterval + 1)
        check(!s.loginExpiryWarning, "no early login warning")
        s.claudeLoginExpiresAt = base.addingTimeInterval(LoginExpiry.warningInterval)
        check(s.loginExpiryWarning, "login warning starts exactly three days before expiry")
        check(s.menuTitle == "⚠︎ ⏸", "login warning remains visible while paused")
        s.paused = false
        check(s.menuTitle == "⚠︎", "login warning remains visible when countdown hidden")
        s.hideCountdown = false
        check(s.menuTitle == "⚠︎ now", "warning covers Claude even when Codex is first")
        s.claudeLoginExpiresAt = base.addingTimeInterval(-1)
        check(s.loginExpiryWarning, "expired login still warns")
        s.claudeLoginExpiresAt = later.addingTimeInterval(30 * 86400)
        check(!s.loginExpiryWarning, "renewal clears login warning")
        s.claudeLoginExpiresAt = nil
        check(!s.loginExpiryWarning, "unknown login expiry does not invent warning")
        let ms = base.timeIntervalSince1970 * 1000
        check(LoginExpiry.claudeDeadline(from: ["claudeAiOauth": ["refreshTokenExpiresAt": ms]]) == base,
              "refresh token milliseconds decoded")
        check(LoginExpiry.claudeDeadline(from: ["expiresAt": ms]) == nil,
              "access token expiry must never substitute for login expiry")
        for invalid: Any in [0, -1, true, "bad", Double.infinity, Double.nan] {
            check(LoginExpiry.claudeDeadline(from: ["refreshTokenExpiresAt": invalid]) == nil,
                  "invalid login deadline is unknown")
        }
    }
}

extension TestSuite {
    func testTemporaryOrder() {
        let soon = base.addingTimeInterval(3600)
        let later = base.addingTimeInterval(7200)
        check(AutomaticOrder.temporaryDeadline(now: base, claudeEnd: later, codexEnd: soon) == soon,
              "temporary order ends at the earliest upcoming window")
        check(AutomaticOrder.temporaryDeadline(now: base, claudeEnd: base, codexEnd: later) == later,
              "an already expired window is not the next expiry")
        check(AutomaticOrder.temporaryDeadline(now: base, claudeEnd: nil, codexEnd: base.addingTimeInterval(-1)) == nil,
              "no upcoming window leaves the deadline undecided")

        let s = Store(preferences: defaults, monitoring: false)
        s.now = base
        s.fiveReset = later
        s.fivePct = 10
        s.codexPrimaryReset = soon
        s.codexPrimaryUsed = 30
        s.swapDisplayedOrder()
        check(s.codexFirst && s.temporaryCodexFirst == nil, "manual mode swap still changes the saved order")
        s.codexFirst = false

        s.automaticSorting = true
        check(s.displayedCodexFirst, "automatic order puts the earlier Codex window first")
        s.swapDisplayedOrder()
        check(!s.displayedCodexFirst && !s.codexFirst, "automatic mode swap overrides display without changing manual order")
        check(s.temporaryOrderUntil == soon, "override lasts until the next window expiry")
        let restored = Store(preferences: defaults, monitoring: false)
        restored.now = base
        check(restored.temporaryCodexFirst == false && restored.temporaryOrderUntil == soon,
              "temporary order survives restart")
        s.fivePct = 100
        check(!s.displayedCodexFirst, "usage changes do not end the temporary order")
        s.now = soon.addingTimeInterval(-1)
        s.expireTemporaryOrderIfNeeded()
        check(!s.displayedCodexFirst && s.temporaryCodexFirst == false, "order holds until the deadline")
        s.now = soon
        check(s.displayedCodexFirst, "automatic order resumes at the deadline")
        s.expireTemporaryOrderIfNeeded()
        check(s.temporaryCodexFirst == nil && s.temporaryOrderUntil == nil, "expired temporary order is cleared")

        s.now = base
        s.fivePct = 10
        s.swapDisplayedOrder()
        check(!s.displayedCodexFirst && s.temporaryCodexFirst == false, "override again")
        s.swapDisplayedOrder()
        check(s.displayedCodexFirst && s.temporaryCodexFirst == nil, "moving back to the automatic order cancels the override")
        s.swapDisplayedOrder()
        s.automaticSorting = false
        check(s.temporaryCodexFirst == nil && s.temporaryOrderUntil == nil, "turning automatic sorting off drops the override")
        s.automaticSorting = true

        s.fiveReset = nil
        s.windowEnd = nil
        s.codexPrimaryReset = nil
        s.fivePct = nil
        s.codexPrimaryUsed = nil
        s.codexFirst = true
        check(s.displayedCodexFirst, "without data automatic order keeps the saved order")
        s.swapDisplayedOrder()
        check(!s.displayedCodexFirst && s.temporaryOrderUntil == nil, "override without any window waits for one")
        s.now = base.addingTimeInterval(86400)
        s.expireTemporaryOrderIfNeeded()
        check(!s.displayedCodexFirst && s.temporaryCodexFirst == false, "undecided override stays without windows")
        let opened = s.now.addingTimeInterval(5 * 3600)
        s.windowEnd = opened
        s.expireTemporaryOrderIfNeeded()
        check(s.temporaryOrderUntil == opened, "first new window becomes the deadline")
        s.now = opened
        s.expireTemporaryOrderIfNeeded()
        check(s.displayedCodexFirst && s.temporaryCodexFirst == nil, "first new window expiry restores automatic order")
    }
}
