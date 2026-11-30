import Foundation

// 参与显示、排序与保活的三款 AI。allCases 的顺序也是默认显示顺序和同分时的固定优先级。
enum AIKind: String, CaseIterable, Identifiable {
    case claude, codex, antigravity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var mark: String {
        switch self {
        case .claude: return "C"
        case .codex: return ">_"
        case .antigravity: return "AG"
        }
    }

    // 去重、丢弃未知值，并把缺失的 AI 按默认顺序补到末尾（旧版本只保存了两款）。
    static func normalizedOrder(_ raw: [String]?) -> [AIKind]? {
        guard let raw else { return nil }
        var order: [AIKind] = []
        for value in raw {
            if let kind = AIKind(rawValue: value), !order.contains(kind) { order.append(kind) }
        }
        return order + allCases.filter { !order.contains($0) }
    }
}
