import Foundation

// Stable preference identifiers; presentation visibility never changes feature state.
enum MenuControl: String, CaseIterable, Identifiable {
    case claude, codex, antigravity, cross, login, query, sort, countdown
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude 保活"
        case .codex: return "Codex 保活"
        case .antigravity: return "Antigravity 保活"
        case .cross: return "交叉保活"
        case .login: return "开机自启"
        case .query: return "自动查询"
        case .sort: return "自动排序"
        case .countdown: return "隐藏倒计时"
        }
    }

    // 没有保存过：全部显示。保存过：新版本新增、用户从未见过的控件（不在 known 里）默认显示，
    // 其余沿用保存的选择。旧版本没有 known 记录，视为只认识 Antigravity 之前的控件。
    static func restoredVisible(saved: [String]?, known: [String]?) -> [String] {
        guard let saved else { return allCases.map(\.rawValue) }
        let knownSet = Set(known ?? allCases.filter { $0 != .antigravity }.map(\.rawValue))
        return saved + allCases.map(\.rawValue).filter { !knownSet.contains($0) && !saved.contains($0) }
    }
}
