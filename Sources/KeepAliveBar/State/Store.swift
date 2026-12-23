import Foundation
import Combine
import ServiceManagement

@MainActor
final class Store: ObservableObject {
    // 同一模块中的按职责扩展共用此状态；所有变更受 MainActor 隔离。
    // 运行标记为 internal 是 Swift 跨文件扩展访问所需，界面只使用发布状态和操作方法。
    // 单例：SwiftUI 场景与 AppDelegate（悬停快照）共用同一份状态
    static let shared = Store()
    let preferences: UserDefaults
    let monitoringEnabled: Bool

    @Published private(set) var claudeSources: Set<ClaudeSource>
    var claudeLocalEnabled: Bool { claudeSources.contains(.local) }
    var claudeCageEnabled: Bool { claudeSources.contains(.cage) }
    var claudeSource: ClaudeSource { claudeCageEnabled && !claudeLocalEnabled ? .cage : .local }
    var claudeSourcesDescription: String {
        ClaudeSource.allCases.filter { claudeSources.contains($0) }.map(\.rawValue).joined(separator: "+")
    }
    let cage: CageServing
    var cageRefreshTask: Task<Bool, Never>?   // 正在进行的一轮 Cage 读取；结果为这一轮是否读了全部账号
    @Published var cageAccounts: [CageAccount] = []
    @Published var cageHistory: [String: CageHistory] { didSet { saveCageHistory() } }
    @Published var cageUsage: [String: CageUsage] = [:]
    @Published var cageErrors: [String: String] = [:]
    @Published var cageLoginDeadlines: [String: Date] = [:]
    @Published var cageError: String?
    @Published var cageLoading = false
    var cagePolledAt: Date?
    var cageUsageQuery: Date?
    var cageLoginNextCheck: [String: Date] = [:]   // 每个账号下一次读取登录有效期的时间
    var cageWeeklyRecheckAt: [String: Date] = [:]
    var cageRosterLoaded = false
    var cageAnchorsSettled = false   // 本来源下第一轮 Cage 额度读取已结束（成功或失败）
    var cageConfirmDelays: [UInt64] = [5, 10, 20, 30, 60]   // 发送后回读新窗口的间隔（秒），与直连保活一致
    var cageLoginCheckInterval: TimeInterval = 6 * 3600     // 登录有效期变化很慢，读取成功后每个账号 6 小时再查
    var cageLoginRetryInterval: TimeInterval = 15 * 60      // 读取失败（超时等）后保留上次结果，15 分钟后重试
    @Published var cageEnvironmentNotice: String?   // Cage 环境未就绪、账号命令暂停时的说明
    @Published var cageKeepaliveID: String?   // 正在确认并保活的 Cage 账号，卡片据此显示“正在保活”
    var claudeGeneration = 0

    func selectClaudeSource(_ source: ClaudeSource) {
        applyClaudeSources([source])
    }

    func setClaudeSource(_ source: ClaudeSource, enabled: Bool) {
        var next = claudeSources
        if enabled {
            next.insert(source)
        } else {
            guard next.count > 1 else { return }
            next.remove(source)
        }
        applyClaudeSources(next)
    }

    private func applyClaudeSources(_ next: Set<ClaudeSource>) {
        guard !next.isEmpty, next != claudeSources else { return }
        let hadLocal = claudeLocalEnabled
        let hadCage = claudeCageEnabled
        let hasLocal = next.contains(.local)
        let hasCage = next.contains(.cage)
        claudeGeneration += 1
        claudeSources = next
        let saved = ClaudeSource.allCases.filter { next.contains($0) }.map(\.rawValue)
        preferences.set(saved, forKey: "claudeSources")
        preferences.set(claudeSource.rawValue, forKey: "claudeSource")
        cancelRefreshRetry()
        refreshRetryFailures = 0
        lastCrossWaitLog.removeAll()
        if hadCage != hasCage {
            cagePolledAt = nil
            cageUsageQuery = nil
            cageRosterLoaded = false
            cageAnchorsSettled = false
            cageError = nil
            cageErrors.removeAll()
            cageUsage.removeAll()
            cageWeeklyRecheckAt.removeAll()
            cageLoginDeadlines.removeAll()
            cageLoginNextCheck.removeAll()
            cageAccounts.removeAll()
            cageEnvironmentNotice = nil
        }
        if hadLocal != hasLocal {
            lastUsageQuery = nil
        }
        guard monitoringEnabled else { return }
        if hasLocal { refreshLoginExpiryIfNeeded() }
        Task { await refresh() }
    }

    @Published var fivePct: Double?
    @Published var fiveReset: Date?       // 接口原始 five_hour.resets_at（窗口过期后可能为 null → nil）
    // windowEnd：我们信任并倒计时的“当前 5h 窗口结束时刻”。只要服务端返回未来的 five_hour.resets_at
    // 就更新它；窗口过期后接口把 resets_at 变 null/过去，它保持粘滞（仍指向旧窗口末尾），
    // 于是能可靠判定“已关闭”并续窗——不依赖 is_active（实测活动期间它也是 false，不可信）。
    @Published var windowEnd: Date? {
        didSet {
            if let end = windowEnd {
                preferences.set(end.timeIntervalSince1970, forKey: "windowEnd")
            } else {
                preferences.removeObject(forKey: "windowEnd")
            }
        }
    }
    @Published var sessionActive: Bool?   // limits[session].is_active —— 仅记日志用，实测不可靠（活动期间也为 false）
    @Published var lastRefresh: Date?     // 上次成功联网刷新时刻（调试用）
    @Published var sevenPct: Double?
    @Published var sevenReset: Date?
    @Published var opusPct: Double?
    @Published var opusReset: Date?
    @Published var sonnetPct: Double?
    @Published var sonnetReset: Date?
    // Codex 用量（本地日志快照）
    @Published var codexAvailable = false
    @Published var codexPlan: String?
    @Published var codexPrimaryUsed: Double?
    @Published var codexPrimaryReset: Date? {
        didSet {
            // nil（空闲）不能抹掉上次已确认的周期，否则重启后会丢失交叉依据。
            // 只有周窗口的套餐不参与交叉保活，周重置时刻也不能冒充 5h 交叉依据。
            if codexHasFiveHour, let end = codexPrimaryReset, end > Date() {
                codexCrossWindowEnd = end
                preferences.set(end.timeIntervalSince1970, forKey: "codexCrossWindowEnd")
            }
        }
    }
    var codexCrossWindowEnd: Date?
    // 当前套餐有没有 5 小时窗口。Pro（$200）近期只有周窗口：这时 codexPrimaryUsed/Reset 承载的是
    // **周窗口**（保活改为锚定周窗口），界面隐藏“5 小时”行、Codex 不参与交叉保活。
    // 只由 wham/usage 或带 5h 桶的 rollout 判定并持久化；未知时按有 5h 处理（沿用旧行为）。
    @Published var codexHasFiveHour = true {
        didSet { if codexHasFiveHour != oldValue { preferences.set(codexHasFiveHour, forKey: "codexHasFiveHour") } }
    }
    @Published var codexWeeklyUsed: Double?
    @Published var codexWeeklyReset: Date?
    @Published var codexSnapshotAt: Date?
    // 服务端明确"当前没有活动 5h 窗口"。只由 wham/usage 置位（本地 rollout 日志区分不出
    // "窗口关着"和"没记录"，那条路走时间兜底）。为 true 时该立刻开火，而不是等 codexPrimaryReset。
    @Published var codexWindowClosed = false
    @Published var codexLastFire: Date?
    @Published var codexLastFireFailed = false
    @Published var codexLastFireResult: String = "" { didSet { codexLastFireResultReset = nil } }
    @Published var codexLastFireResultReset: Date?
    // Antigravity 额度（只显示，不参与保活、排序和菜单栏倒计时）。本机没有 agy 时整块隐藏。
    @Published var antigravityAvailable = false
    @Published var antigravityQuotas: [AntigravityQuota] = []
    @Published var antigravityQueriedAt: Date?     // 上次成功查询的时刻
    @Published var antigravityError: String?
    @Published var antigravityQuerying = false
    var lastAntigravityPoll: Date?
    var antigravityQueryTask: Task<Bool, Never>?
    let antigravityPollIntervalSec: TimeInterval = 600      // 只显示额度时的后台查询间隔
    let antigravityKeepalivePollSec: TimeInterval = 300     // 开启保活时的后台查询间隔
    // Antigravity 保活（只维护 Gemini 组的 5h 窗口）
    @Published var antigravityLastFire: Date?
    @Published var antigravityLastFireFailed = false
    @Published var antigravityLastFireResult: String = "" { didSet { antigravityLastFireResultReset = nil } }
    @Published var antigravityLastFireResultReset: Date?
    var antigravityLastAttempt: Date?
    var antigravityActing = false
    var antigravityWeeklyBlockLoggedAt: Date?
    // 交叉保活锚点：最近确认的 Gemini 组 5h 窗口结束时刻，nil 快照不抹掉。
    var antigravityCrossWindowEnd: Date?
    let antigravityBufferSec: TimeInterval = 90
    let antigravityRetryIntervalSec: TimeInterval = 180
    @Published var claudeLoginExpiresAt: Date?
    var lastLoginExpiryCheck: Date?
    var checkingLoginExpiry = false
    @Published var lastError: String?
    @Published var lastFire: Date?
    @Published var lastFireFailed = false
    @Published var lastFireResult: String = "" { didSet { lastFireResultReset = nil } }
    @Published var lastFireResultReset: Date?
    @Published var busyFiring = false
    @Published var now: Date = Date()
    @Published var clockNow: Date = Date() // 菜单栏时钟独立按整分钟更新，不使用保活 tick 的快照。
    // 保活开关拆成两路：Claude / Codex 各自独立，互不影响（旧版单一 autoEnabled 键在 init 里迁移）
    @Published var claudeAutoEnabled: Bool {
        didSet { preferences.set(claudeAutoEnabled, forKey: "claudeAutoEnabled") }
    }
    @Published var codexAutoEnabled: Bool {
        didSet { preferences.set(codexAutoEnabled, forKey: "codexAutoEnabled") }
    }
    // 新功能默认关闭：开启后才会用 agy 发保活请求。
    @Published var antigravityAutoEnabled: Bool {
        didSet { preferences.set(antigravityAutoEnabled, forKey: "antigravityAutoEnabled") }
    }
    @Published var crossKeepaliveEnabled: Bool {
        didSet { preferences.set(crossKeepaliveEnabled, forKey: "crossKeepaliveEnabled") }
    }
    @Published var crossCentered: Bool {
        didSet { preferences.set(crossCentered, forKey: "crossCentered") }
    }
    @Published var crossIntervalMinutes: Double {
        didSet { preferences.set(CrossKeepalivePolicy.minutes(crossIntervalMinutes), forKey: "crossIntervalMinutes") }
    }
    @Published var launchAtLogin: Bool = false
    @Published var paused: Bool {                                 // 暂停：停止 GET 与续窗
        didSet { preferences.set(paused, forKey: "paused") }
    }
    @Published var autoQueryOnOpen: Bool {                        // 打开菜单栏弹窗时是否自动查询一次用量
        didSet { preferences.set(autoQueryOnOpen, forKey: "autoQueryOnOpen") }
    }
    @Published var timeZoneSelection: String {
        didSet {
            preferences.set(DisplayTimeZone.normalized(timeZoneSelection), forKey: "displayTimeZone")
            refreshMenuClock()
        }
    }
    @Published var hideCountdown: Bool {                          // 隐藏下行倒计时，时钟仍显示
        didSet { preferences.set(hideCountdown, forKey: "hideCountdown") }
    }
    @Published var visibleMenuControls: [String] {
        didSet { preferences.set(visibleMenuControls, forKey: "visibleMenuControls") }
    }
    func showsMenuControl(_ control: MenuControl) -> Bool {
        visibleMenuControls.contains(control.rawValue)
    }
    // 两个区域使用同一份配置分组，并保持原始控件顺序。
    func menuControls(hidden: Bool) -> [MenuControl] {
        MenuControl.allCases.filter { showsMenuControl($0) != hidden }
    }

    func setMenuControl(_ control: MenuControl, visible: Bool) {
        visibleMenuControls.removeAll { $0 == control.rawValue }
        if visible { visibleMenuControls.append(control.rawValue) }
    }

    @Published var menuBarFillOpacity: Double {
        didSet { preferences.set(menuBarFillOpacity, forKey: "menuBarFillOpacity") }
    }
    @Published var menuBarTrackOpacity: Double {
        didSet { preferences.set(menuBarTrackOpacity, forKey: "menuBarTrackOpacity") }
    }

    static func normalizedOpacity(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : fallback
    }

    @Published var popupOpen = false                              // 主弹窗是否正开着（悬停快照据此避让，见 HoverSnapshot）
    // 手动显示顺序（三款 AI）。旧版只存 codexFirst，init 里迁移。
    @Published var aiOrder: [AIKind] {
        didSet { preferences.set(aiOrder.map(\.rawValue), forKey: "aiOrder") }
    }
    // 兼容旧接口：Codex 是否排在 Claude 之前；写入时只交换这两款的位置。
    var codexFirst: Bool {
        get { Self.codexBeforeClaude(aiOrder) }
        set {
            guard newValue != codexFirst,
                  let c = aiOrder.firstIndex(of: .claude), let x = aiOrder.firstIndex(of: .codex) else { return }
            aiOrder.swapAt(c, x)
        }
    }
    nonisolated static func codexBeforeClaude(_ order: [AIKind]) -> Bool {
        (order.firstIndex(of: .codex) ?? 1) < (order.firstIndex(of: .claude) ?? 0)
    }
    @Published var automaticSorting: Bool {
        didSet {
            preferences.set(automaticSorting, forKey: "automaticSorting")
            clearTemporaryOrder()   // 切换排序方式时丢弃临时顺序
        }
    }
    // 自动排序下在弹窗点标题临时调整的顺序（不改 aiOrder）；到 temporaryOrderUntil 即恢复自动排序。
    // temporaryOrderUntil 为 nil：设置时没有未来窗口，由 expireTemporaryOrderIfNeeded 等首个新窗口出现再定。
    @Published var temporaryOrder: [AIKind]? {
        didSet { storeOptional(temporaryOrder?.map(\.rawValue), forKey: "temporaryOrder") }
    }
    var temporaryCodexFirst: Bool? { temporaryOrder.map(Self.codexBeforeClaude) }
    @Published var temporaryOrderUntil: Date? {
        didSet { storeOptional(temporaryOrderUntil?.timeIntervalSince1970, forKey: "temporaryOrderUntil") }
    }
    private func storeOptional(_ value: Any?, forKey key: String) {
        if let value { preferences.set(value, forKey: key) } else { preferences.removeObject(forKey: key) }
    }
    let bufferSec: TimeInterval = 90        // 真实重置时刻之后再等这么久才发（确保旧窗口确已关闭）
    let retryIntervalSec: TimeInterval = 180 // 两次“尝试”最小间隔：失败/未续窗时按此退避重试（3 分钟）
    let refreshRetryIntervalSec: TimeInterval = 180 // 用量查询失败/缺少窗口时间时的退避基数（3 分钟起，指数增长）
    let refreshRetryMaxIntervalSec: TimeInterval = 1800 // 退避上限 30 分钟
    let codexBufferSec: TimeInterval = 90
    let codexRetryIntervalSec: TimeInterval = 180
    let codexFallbackSec: TimeInterval = 18000 // 没有 reset 快照时，连续 5 小时后首次激活
    let codexMinRefireSec: TimeInterval = 17400 // 成功后至少 4h50m 不重复发送
    var lastAttempt: Date?          // 上次尝试时间（成功/失败都记）
    var codexLastAttempt: Date?
    var codexNoSnapshotSince: Date?
    var weeklyBlockLoggedAt: Date?  // Codex 周限拦截日志的节流时刻（每小时最多一条）
    var claudeWeeklyRecheckAt: Date? // Claude 周限满时的下次联网复查时刻（稀疏复查，不再 3 分钟一轮）
    // 上一次完整刷新（启动、定时查询、手动、打开弹窗、失败重试）开始的时间。定时查询从它算起，
    // 刚做过完整刷新就不再重复：v1.3.1 启动后第一个 tick 会紧接着启动刷新再读一遍全部 Cage 账号。
    var lastFullRefresh: Date?
    var periodicRefreshing = false
    var lastCrossWaitLog: [String: Date] = [:]
    var lastCodexPoll: Date?
    var codexUsageSourceLoggedAt: Date?   // "退回 rollout" 提示的节流时刻（每小时最多一条）
    var codexActing = false
    var codexUsageReadOnce = false   // 本次启动后 Codex 额度已读过一次（成功或失败），见 awaitingCrossUsage
    var refreshRetryTask: Task<Void, Never>?
    var refreshRetryFailures = 0     // 连续失败次数 → scheduleRefreshRetry 的指数退避指数（成功即清零）
    var usageRateLimited = false     // 上一次 usage GET 是 429 → 打开弹窗不再自动查询，交给退避定时器（拿到 200 清掉）
    var lastUsageQuery: Date?        // 上一次真正发出 usage GET 的时刻 → 打开弹窗的自动查询按此节流
    var busyRefreshingToken = false  // token 刷新单飞：只防自己并发；与 CLI 的竞态靠“有 claude 进程就不换”规避（见 ClaudeTokenPolicy）
    let keychainService = "Claude Code-credentials"
    let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    // ---- 直连保活 ----------------------------------------------------------
    // 保活只需要"一条计费到订阅的推理请求"。CLI 会额外背上工具定义、系统提示词、全局
    // CLAUDE.md/AGENTS.md、skills 清单——对"开窗"毫无贡献，却占了 99.9% 的 token。
    // 实测（2026-09-06，同机同账号）：
    //   claude -p 'Reply OK' --model haiku    → 22,698 in / 51 out
    //   直连 POST /v1/messages                →      8 in /  1 out
    //   codex exec 'Reply OK'                 → 13,871 in / 16 out
    //   直连 POST .../codex/responses         →     14 in / 16 out
    // Codex 侧已实证：一条 30 token 的裸 HTTP 请求确实开出完整的新 5 小时窗口。
    // **没有自动降级**：直连失败或"发了但没开出窗口"时会明确报错并按原节奏重试，
    // 好让问题第一时间暴露，而不是被 CLI 补发掩盖成"一切正常"。
    // 想整体退回 CLI 写法：UserDefaults 里把 directFire 设为 false（无 UI 开关，调试用）。
    let claudeAPIURL = URL(string: "https://api.anthropic.com/v1/messages")!
    let claudeAPIModel = "claude-haiku-4-5-20251001"   // CLI 收别名(haiku)，HTTP 要完整 id
    let codexResponsesURL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    let codexUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    var directFireEnabled: Bool {
        (preferences.object(forKey: "directFire") as? Bool) ?? true
    }

    private var tickTimer: Timer?
    var clockTimer: Timer?
    var clockSubscriptions = Set<AnyCancellable>()
    var acting = false   // 正在处理“窗口关闭”（联网确认+续窗），防重入

    var home: String { NSHomeDirectory() }
    var supportDir: String { "\(NSHomeDirectory())/Library/Application Support/KeepAliveBar" }

    // 每次保活使用一个全新的系统临时目录。命令结束后由调用方立即删除，避免留下
    // 任何项目文件、CLAUDE.md、git 元数据或历史保活目录可被下一次命令读取。
    func makeTemporaryKeepaliveDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeepAliveBar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    init(preferences: UserDefaults = .standard, monitoring: Bool = true, cage: CageServing = CageClient()) {
        self.cage = cage
        if let saved = preferences.stringArray(forKey: "claudeSources") {
            let decoded = Set(saved.compactMap(ClaudeSource.init(rawValue:)))
            self.claudeSources = decoded.isEmpty ? [.local] : decoded
        } else {
            let legacy = ClaudeSource(rawValue: preferences.string(forKey: "claudeSource") ?? "") ?? .local
            self.claudeSources = [legacy]
        }
        // 旧版把 Cage 缓存里表示“窗口未开始”的 resets_at=0 存成了 1970 年的窗口末尾，读入时丢弃。
        self.cageHistory = (preferences.data(forKey: "cageHistory").flatMap {
            try? JSONDecoder().decode([String: CageHistory].self, from: $0)
        } ?? [:]).mapValues { history in
            var history = history
            if let end = history.windowEnd, end.timeIntervalSince1970 <= 0 { history.windowEnd = nil }
            return history
        }
        self.preferences = preferences
        self.monitoringEnabled = monitoring
        let legacyCodexFirst = preferences.bool(forKey: "codexFirst")
        self.aiOrder = AIKind.normalizedOrder(preferences.stringArray(forKey: "aiOrder"))
            ?? (legacyCodexFirst ? [.codex, .claude, .antigravity] : AIKind.allCases)
        self.automaticSorting = preferences.bool(forKey: "automaticSorting")
        if let saved = AIKind.normalizedOrder(preferences.stringArray(forKey: "temporaryOrder")) {
            self.temporaryOrder = saved
        } else if let legacy = preferences.object(forKey: "temporaryCodexFirst") as? Bool {
            self.temporaryOrder = legacy ? [.codex, .claude, .antigravity] : AIKind.allCases
        }
        if let t = preferences.object(forKey: "temporaryOrderUntil") as? Double {
            self.temporaryOrderUntil = Date(timeIntervalSince1970: t)
        }
        // 迁移：旧版只有一个 autoEnabled，拆分后它作为两路开关的默认值（都没写过新键时）
        let legacyAuto = (preferences.object(forKey: "autoEnabled") as? Bool) ?? true
        self.claudeAutoEnabled = (preferences.object(forKey: "claudeAutoEnabled") as? Bool) ?? legacyAuto
        self.codexAutoEnabled = (preferences.object(forKey: "codexAutoEnabled") as? Bool) ?? legacyAuto
        self.antigravityAutoEnabled = preferences.bool(forKey: "antigravityAutoEnabled")
        self.crossKeepaliveEnabled = preferences.bool(forKey: "crossKeepaliveEnabled")
        self.crossCentered = preferences.bool(forKey: "crossCentered")
        self.crossIntervalMinutes = CrossKeepalivePolicy.minutes(
            (preferences.object(forKey: "crossIntervalMinutes") as? Double) ?? 120)
        if let t = preferences.object(forKey: "codexCrossWindowEnd") as? Double {
            self.codexCrossWindowEnd = Date(timeIntervalSince1970: t)
        }
        self.codexHasFiveHour = (preferences.object(forKey: "codexHasFiveHour") as? Bool) ?? true
        self.paused = preferences.bool(forKey: "paused")   // 默认 false
        self.autoQueryOnOpen = (preferences.object(forKey: "autoQueryOnOpen") as? Bool) ?? true
        // 缺少配置才恢复原始的全部显示布局；已保存的空数组代表全部隐藏。
        self.visibleMenuControls = MenuControl.restoredVisible(
            saved: preferences.stringArray(forKey: "visibleMenuControls"),
            known: preferences.stringArray(forKey: "knownMenuControls"))
        preferences.set(MenuControl.allCases.map(\.rawValue), forKey: "knownMenuControls")
        self.menuBarFillOpacity = Self.normalizedOpacity(
            (preferences.object(forKey: "menuBarFillOpacity") as? Double) ?? 1, fallback: 1)
        self.menuBarTrackOpacity = Self.normalizedOpacity(
            (preferences.object(forKey: "menuBarTrackOpacity") as? Double) ?? 0.22, fallback: 0.22)
        self.timeZoneSelection = DisplayTimeZone.normalized(preferences.string(forKey: "displayTimeZone"))
        self.hideCountdown = preferences.bool(forKey: "hideCountdown")   // 默认 false（显示倒计时）
        if let t = preferences.object(forKey: "windowEnd") as? Double {
            self.windowEnd = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "lastFire") as? Double {
            self.lastFire = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "codexLastFire") as? Double {
            self.codexLastFire = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "codexLastAttempt") as? Double {
            self.codexLastAttempt = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "antigravityLastFire") as? Double {
            self.antigravityLastFire = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "antigravityLastAttempt") as? Double {
            self.antigravityLastAttempt = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "antigravityCrossWindowEnd") as? Double {
            self.antigravityCrossWindowEnd = Date(timeIntervalSince1970: t)
        }
        if let t = preferences.object(forKey: "codexNoSnapshotSince") as? Double {
            self.codexNoSnapshotSince = Date(timeIntervalSince1970: t)
        }
        guard monitoring else { return } // 测试仅恢复状态，不启动网络、定时器或授权预热
        refreshLoginExpiryIfNeeded()
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        let needsBootstrap = claudeCageEnabled || (claudeLocalEnabled && windowEnd == nil)
        log("APP start (Claude=\(claudeSourcesDescription) claudeAuto=\(claudeAutoEnabled) codexAuto=\(codexAutoEnabled) antigravityAuto=\(antigravityAutoEnabled) paused=\(paused)) — \(needsBootstrap ? "立即拉取" : "5 分钟后首次拉取")")
        if needsBootstrap {
            // 没有持久化时间（菜单栏会显示“–”）或 Cage：立即恢复状态。
            Task { await refresh() }
        } else {
            // 有持久化时间：沿用 5 分钟启动缓冲，首次拉取交给定时查询（从启动时刻起算）。
            // 不另起延时任务，免得和同一时刻到期的定时查询重复查询。
            lastFullRefresh = Date()
        }
        // 每 5 秒：本地倒计时 + 到点判断 + 各家用量的定时查询（见 tick）
        tickTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        startMenuClock()
        warmupIfNeeded()
    }

}
