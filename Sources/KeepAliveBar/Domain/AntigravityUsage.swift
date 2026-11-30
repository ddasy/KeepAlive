import Foundation

// Antigravity CLI 额度：`agy -p "/usage" --output-format json` 输出里的 command.data。
// 这是 print 模式的只读斜杠命令：不发起模型对话、不消耗额度、不留下会话。
// 实测（2026-11-30，agy 1.5.19）结构：
//   command.data.groups[] = { name, buckets[] = { id, name, window: "5h"|"weekly",
//                                                 remaining_fraction: 0…1, reset_time: ISO8601 } }
// 组内模型共享额度。尚未用过的窗口 reset_time 为 1970-01-01T00:00:00Z，表示还没开始计时。
struct AntigravityUsageOutput: Decodable {
    struct Command: Decodable { let name: String?; let data: Payload? }
    struct Payload: Decodable { let groups: [Group]? }
    struct Group: Decodable { let name: String?; let buckets: [Bucket]? }
    struct Bucket: Decodable {
        let id: String?
        let name: String?
        let window: String?
        let remaining_fraction: Double?
        let reset_time: String?
    }
    let status: String?
    let command: Command?
}

struct AntigravityQuota: Equatable, Identifiable {
    enum Window: Equatable {
        case fiveHour, weekly, other(String)

        var label: String {
            switch self {
            case .fiveHour: return "5小时"
            case .weekly: return "周限"
            case .other(let name): return name
            }
        }

        var order: Int {
            switch self {
            case .fiveHour: return 0
            case .weekly: return 1
            case .other: return 2
            }
        }
    }

    let id: String
    let group: String
    let window: Window
    let usedPercent: Double?   // 已用，与 Claude/Codex 区块口径一致
    let resetsAt: Date?        // nil：窗口还没开始计时（接口返回 1970 纪元）或未知

    var title: String { "\(group) · \(window.label)" }
}

enum AntigravityUsage {
    // 解析 stdout。失败（非 JSON、status 非 SUCCESS、没有任何额度桶）返回 nil。
    static func parse(_ output: String) -> [AntigravityQuota]? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let data = String(output[start...end]).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AntigravityUsageOutput.self, from: data),
              decoded.status == nil || decoded.status == "SUCCESS",
              let groups = decoded.command?.data?.groups else { return nil }

        var quotas: [AntigravityQuota] = []
        for (groupIndex, group) in groups.enumerated() {
            let title = groupTitle(group.name ?? "")
            let buckets = (group.buckets ?? []).enumerated().map { index, bucket -> AntigravityQuota in
                let window = windowKind(bucket.window, name: bucket.name)
                let used = bucket.remaining_fraction.map { (1 - min(1, max(0, $0))) * 100 }
                return AntigravityQuota(
                    id: bucket.id ?? "\(groupIndex)-\(index)",
                    group: title,
                    window: window,
                    usedPercent: used,
                    resetsAt: resetDate(bucket.reset_time))
            }
            quotas += buckets.enumerated()
                .sorted { ($0.element.window.order, $0.offset) < ($1.element.window.order, $1.offset) }
                .map(\.element)
        }
        return quotas.isEmpty ? nil : quotas
    }

    // "Gemini Models" → "Gemini"，"Claude and GPT models" → "Claude"；其他组去掉 " Models" 后缀。
    static func groupTitle(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gemini") { return "Gemini" }
        var title = name.trimmingCharacters(in: .whitespaces)
        if title.lowercased().hasSuffix(" models") { title = String(title.dropLast(" models".count)) }
        return title.isEmpty ? "Antigravity" : title
    }

    // 只给 Gemini 组保活（用户决定 Claude 组不保活）：用组内最便宜的模型发一条 Reply OK，
    // 即开出该组的 5h 窗口（窗口从消息时刻起算，无半点网格）。
    // 实测 agy 1.5.19：gemini-3.8-flash-low 一次约 1.1 万输入 token（agy 自带系统提示词），11 秒。
    // 返回 nil 的组只显示额度，不参与保活、倒计时、排序和交叉调度。
    static func keepaliveModel(forGroup group: String) -> String? {
        group == "Gemini" ? "gemini-3.8-flash-low" : nil
    }

    // `agy -p ... --output-format json` 的单轮结果：只关心状态和会话 ID（用于事后删除会话）。
    struct PromptResult: Decodable {
        let conversation_id: String?
        let status: String?
    }

    static func parsePrompt(_ output: String) -> PromptResult? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,
              let data = String(output[start...end]).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PromptResult.self, from: data)
    }

    static func windowKind(_ window: String?, name: String?) -> AntigravityQuota.Window {
        switch window?.lowercased() {
        case "5h": return .fiveHour
        case "weekly": return .weekly
        default: return .other(name ?? window ?? "额度")
        }
    }

    // 1970 纪元（或任何 2001 年以前的值）是“未开始计时”的占位，不是真实重置时刻。
    static func resetDate(_ value: String?) -> Date? {
        guard let date = parseISO(value), date.timeIntervalSinceReferenceDate > 0 else { return nil }
        return date
    }
}
