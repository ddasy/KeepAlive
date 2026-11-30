import Foundation

enum AutomaticOrder {
    struct Entry {
        let end: Date?
        let used: Double?
    }

    // 两两比较规则（与原来 Claude/Codex 二选一完全一致）：
    //   1. 两边用量都已知：用满(≥100%)的排到未用满的后面；都用满视为平局。
    //   2. 否则比 5 小时内的到期时刻：较早者在前；只有一方有时刻则它在前。
    //   3. 平局保持当前顺序。
    // 用稳定插入排序合成多方顺序：两款时结果与原规则逐字相同。
    static func order(current: [AIKind], now: Date, entries: [AIKind: Entry]) -> [AIKind] {
        func usage(_ entry: Entry?) -> Double? {
            guard let used = entry?.used, used.isFinite, used >= 0 else { return nil }
            // 过期快照中的 100% 不再代表当前窗口已用尽。
            return entry?.end.map { $0 <= now } == true ? 0 : used
        }
        func deadline(_ entry: Entry?) -> Date? {
            guard let end = entry?.end, end > now, end.timeIntervalSince(now) <= 5 * 3600 else { return nil }
            return end
        }
        func precedes(_ a: AIKind, _ b: AIKind) -> Bool {
            if let ua = usage(entries[a]), let ub = usage(entries[b]) {
                if ua < 100 && ub >= 100 { return true }
                if ua >= 100 && ub < 100 { return false }
                if ua >= 100 && ub >= 100 { return false }
            }
            switch (deadline(entries[a]), deadline(entries[b])) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            default: return false
            }
        }
        var result: [AIKind] = []
        for kind in current {
            if let index = result.firstIndex(where: { precedes(kind, $0) }) {
                result.insert(kind, at: index)
            } else {
                result.append(kind)
            }
        }
        return result
    }

    static func codexFirst(current: Bool, now: Date,
                           claudeEnd: Date?, claudeUsed: Double?,
                           codexEnd: Date?, codexUsed: Double?) -> Bool {
        order(current: current ? [.codex, .claude] : [.claude, .codex], now: now,
              entries: [.claude: Entry(end: claudeEnd, used: claudeUsed),
                        .codex: Entry(end: codexEnd, used: codexUsed)]).first == .codex
    }
}

extension AutomaticOrder {
    // 自动排序下的临时手动顺序在“下一次任一 AI 的 5h 窗口到期”时失效：
    // 取设置时仍在未来的最早到期时刻；都未知或已过期时返回 nil，等首个新窗口出现再定。
    static func temporaryDeadline(now: Date, ends: [Date?]) -> Date? {
        ends.compactMap { $0 }.filter { $0 > now }.min()
    }

    static func temporaryDeadline(now: Date, claudeEnd: Date?, codexEnd: Date?) -> Date? {
        temporaryDeadline(now: now, ends: [claudeEnd, codexEnd])
    }
}
