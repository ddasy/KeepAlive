# KeepAliveBar 工程结构

菜单栏应用是一个 Swift 模块，使用 SwiftUI / AppKit，最低目标为 macOS 13。
构建仍使用系统 swiftc，不要求 Xcode 工程或第三方包。纯后台 launchd 脚本是一条独立运行路径。

## 目录与职责

| 目录 | 职责 | 维护入口 |
|---|---|---|
| `Sources/KeepAliveBar/App` | 应用入口、菜单栏装配、悬停窗口、图标 | `KeepAliveBarApp.swift`、`HoverSnapshot.swift`、`MenuBarArtwork.swift` |
| `State` | ObservableObject 状态、设置恢复、生命周期与用户操作 | `Store.swift`、`Store+Lifecycle.swift` |
| `Domain` | 接口数据结构与无副作用决策 | `UsageModels.swift`、`AutomaticOrder.swift`、`CrossKeepalivePolicy.swift` |
| `Scheduling` | 周限拦截、交叉等待、定时推进、Claude 到期确认 | `Store+Scheduling.swift` |
| `Providers` | Claude/Codex/Antigravity 凭据、用量获取与保活请求 | 按 AI 和查询/保活职责命名的 `Store+*.swift` |
| `Infrastructure` | 外部进程、环境路径、诊断日志 | `Shell.swift`、`Store+Environment.swift`、`Store+Logging.swift` |
| `Presentation` | 当前显示顺序、菜单栏倒计时、日期和用量展示辅助 | `Store+Presentation.swift`、`DisplayFormatting.swift` |
| `Views` | 用量界面、设置控件、弹窗和快照组合 | `UsageViews.swift`、`SettingsViews.swift`、`PopoverViews.swift` |
| `tests` | 策略、展示、状态调度、设置隔离测试 | `TestMain.swift` 统一入口 |

这里的目录是同一编译模块内的职责划分，不是独立的 Swift package。`Store+…` 文件仍是同一个 Store 的扩展。
保留这一点是为了让交叉保活、异步请求和界面使用同一份状态及执行锁。
若未来需要在 CLI 或其他产品中复用网络客户端，再将请求与解析提取成独立服务；不要为每个文件新建 Store。

## 状态和依赖约束

- `Store` 及其扩展受 `@MainActor` 隔离。视图通过环境读取 Store，状态项和悬停窗口使用 `Store.shared`。
- `Store.swift` 存放发布状态、运行标记和初始化。按职责扩展需要跨文件访问的标记使用模块内访问级别；视图不直接修改执行锁、重试计数等运行状态。
- 偏好设置通过 `Store(preferences:monitoring:)` 注入。生产默认 `.standard`，保留原 bundle ID、所有设置键和持久化格式。
- 测试使用每次运行独有的 UserDefaults suite，并传入 `monitoring: false`。该参数只禁止初始化时启动任务，不会使显式调用网络/保活方法自动变成模拟操作。
- 所有新增设置读写都走 `preferences`，不要在扩展里重新使用 `UserDefaults.standard`。
- 排列、图标、倒计时共同依据 `displayedCodexFirst`；自动排序只读取已知数据，不触发查询。
- 自动排序下弹窗手动调整只写 `temporaryCodexFirst`（不改 `codexFirst`），到 `temporaryOrderUntil`（设置时最早的未来 5h 到期）即由 tick 清除、恢复自动排序。
- `windowEnd` 和 `codexCrossWindowEnd` 是保留的窗口锚点。nil 快照不能随意抹掉它们；Codex 空闲时滚动的 reset 也不能当成新窗口。
- 交叉等待和执行锁继续统一管理。不要因为移动方法而改变 guard 的先后顺序、await 前后的锁范围、重试节奏或 API/CLI 回退策略。
- 日志不得写入 access token、refresh token 或完整凭据输出。
- Claude token 只在本机没有任何 claude 进程时由 App 刷新；有进程（含闲置会话）时 App 只读钥匙串，过期就等 CLI 刷新、不发请求。refresh token 每用一次就轮换，两边同时刷新会导致全体掉线。规则在 `Domain/ClaudeTokenPolicy.swift`。

## 新增功能放哪里

1. 新增排序或调度规则：先将判断放到 `Domain`，使用显式时间和输入值，添加边界测试，再接入 Store。
2. 新增展示字段：在 `Presentation` 统一计算，视图消费结果；涉及置顶 AI 时同时检查菜单栏与悬停预览。
3. 新增设置：在 Store 声明、恢复和保存，在 `SettingsViews` 添加控件，测试默认值与重启恢复。
4. 修改 API、凭据或保活：进入对应 `Providers` 文件；系统命令公共机制放到 `Infrastructure`。
5. 新增 AI：现有排序输入是 Claude/Codex 两方，必须同步扩展领域策略、发布状态、调度、展示和测试，不能只新增一个视图区块。

## 三款 AI 与 Antigravity

- `Domain/AIKind.swift` 定义 Claude / Codex / Antigravity。显示顺序存为 `aiOrder`（旧 `codexFirst` 自动迁移；`codexFirst`、`swapDisplayedOrder` 保留为兼容接口）。
- 自动排序 `AutomaticOrder.order` 用两两规则做稳定插入排序，两款时与原规则逐字一致。
- 用量定时查询与保活、交叉保活相互独立，都在 5 秒一次的 `tick` 里调度：本地凭据的 Claude 没暂停就每 5 分钟查一次（`claudeUsagePollEnabled` → `refreshClaudeUsage`，只查 Claude，不读 Codex），从上一次任意完整刷新算起；查询失败或 429 时交给 `scheduleRefreshRetry` 的指数退避（3 分钟起翻倍、封顶 30 分钟），退避期间定时查询跳过、不取消退避；本地凭据有保活正在进行（`anyKeepaliveActing`）时也先不查（Cage 不受此限），避免与到点确认的查询并发。查询进行中（`periodicRefreshing`）Claude 自己的到点判断会等它读完；Codex / Antigravity 只在交叉保活生效时等（`keepaliveWaitsForPoll`）。启动时有持久化窗口就沿用 5 分钟缓冲（首次拉取即第一次定时查询），否则立即拉取。Codex 与 Antigravity 各有自己的查询节奏；Cage 见下文。
- 交叉保活的参与者（`crossParticipants`）是开启了保活、且周限未用尽的窗口，每个 Cage 账号单独计算，至少两个才生效。周限用尽的一方不计入参与数，也不作为其他方的参照，越过周重置时刻后自动重新加入；`keepaliveMembers` 保留包含它们在内的全部窗口，供界面提示。显示上，周限用尽的 5 小时用量按 100% 处理（`Store.fiveHourShown` / `weeklyFull`，Antigravity 按组判断），覆盖卡片、菜单栏填充和自动排序；保活判断仍读原始数据。5 小时窗口到期（或尚未开始）时，卡片用 `PendingKeepalive`（`*PendingKeepalive`，见 `Store+Presentation.swift`）代替「重置 —」：预计激活时间取到期后的缓冲、失败退避、交叉保活等待中最晚的一个，另有正在保活 / 已暂停 / 未开启三种说明。每款以其他参与者中最新的窗口起点为参照；居中模式还按每方每 5 小时续窗一次推算其下一轮起点，目标与之相距不到半个间隔时顺延一个间隔（`CrossKeepalivePolicy.centeredDeferredUntil(otherStarts:)`），逾期超过一个间隔未续窗的一方不参与占位判断。居中间隔 = 5 小时 ÷ 参与数（两款 150 分钟、三款 100 分钟）；阈值上限两款 145、三款 95 分钟，保存值不变，只按上限生效。同时到期时由 `CrossKeepalivePolicy.firstDue` 决定谁先开火。
- Antigravity 额度来自 `agy -p "/usage" --output-format json`（只读，不耗额度）。显示所有组；**只有 Gemini 组参与保活**、倒计时、排序和交叉调度（`AntigravityUsage.keepaliveModel`），Claude 组只显示。
- Antigravity 保活：先重新查询确认，再对 5h 窗口未开始或已到期的 Gemini 组运行 `agy -p "Reply OK" --model gemini-3.8-flash-low`，删除产生的会话，最后回读额度确认新窗口。子进程走 `Shell.runDisclaimedToFile`（临时目录、钥匙串责任脱钩、超时强杀）。
- 额度查询：开启保活时每 5 分钟、否则每 10 分钟；打开弹窗距上次超过 60 秒也查；手动「刷新」立即查；暂停时不查。本机没有 `agy` 时 Antigravity 整体隐藏。
- reset_time 为 1970 纪元表示窗口尚未开始计时。

## Claude 配置来源：Cage

- Cage 模式下，每个已就绪的 Cage 账号都是一个独立的 Claude 环境，各自运行与本地相同的流程：读额度 → 粘滞的 `windowEnd` → 到期后先联网确认 → 发送 → 回读确认新窗口。逻辑在 `Providers/Store+Cage.swift`，按账号保存 `cageHistory`（持久化）和 `cageUsage`（最新读数）。
- Cage 只承担三件事（`Infrastructure/CageClient.swift`）：只读的账号列表 `cage agent call claude-accounts.get`、只读的环境状态 `cage agent call status`，以及进入账号环境的入口 `cage account run <id> -- …`。后者会进入该账号的网络命名空间、时区和 `CLAUDE_CONFIG_DIR`。
- **`cage account run` 是项目命令，会把调用时的工作目录共享进虚拟机**：写入 `~/.claude-cage/projects.json`，并为它单独保留一条 SSH 连接承载 sshfs 挂载，不会自动撤销。v1.3.0 每次调用都在一个新的临时目录里执行，一小时内积累了 37 个共享，最终导致 Cage 的 SSH 通道中断、外网被关闭。现在的约束：
  - 每个账号固定使用 `~/.local/state/keepalivebar/cage/account-<id>`（权限 0700，保持为空）。同一账号的所有命令复用这一个目录，账号之间互不共用，Cage 里每个账号最多一条共享。管理命令（`agent call`）不共享目录，固定使用 `…/cage/agent`。
  - 路径不能含空格、引号、反斜杠或控制字符，否则 Cage 拒绝共享，所以不放在 `Application Support` 下。账号 ID 不是纯字母数字时，用哈希作目录名。
  - 目录本身保留：删掉会让 Cage 留下一条指向不存在路径的登记。清理只删本程序的命令产生的东西（`CageWorkdirs.begin` / `finish`）：
    - 命令前，工作目录及其上两级（`cage`、`keepalivebar`）必须是本用户的普通文件夹，任何一级是软链接都停止调用，避免被重定向到别处删东西。
    - 本程序从不往工作目录里放文件，所以命令前目录必须为空；有不明文件就报错停止，不删。命令开始前在 `cage/` 下写一个 `.<目录名>.running` 标记（`cage/` 本身不会被共享），命令后删掉目录里新出现的内容（软链接只删链接本身），清空后再删标记。命令中途被打断留下标记时，下一次调用会先把它的残留清掉。
  - 输入/输出文件放在 `$TMPDIR/KeepAliveCage-*`，用完即删；因退出 App 中断而残留的，在首次调用时及之后每小时清理一次（只清超过 10 分钟的）。
  - 不要改回每次调用新建目录，也不要用家目录、项目目录或任何会变化的目录作工作目录。
- 所有 Cage 命令全局串行（`CageCommandGate`），每条命令在独立进程组里运行：超时先对整组发 SIGTERM（cage 会收尾虚拟机里的会话），宽限 5 秒后再 SIGKILL；App 退出（菜单退出或 `pkill` 的 SIGTERM）时走同一套收尾：先 SIGTERM，最多等 3 秒，仍有成员的组整组 SIGKILL（`Shell.terminateTrackedGroups`）。`build-app.sh` 会等旧实例真正退出后再替换并启动。
- 环境检查：`cage account run` 遇到环境没在运行时会**自动启动 Cage 环境**（没有关闭这一行为的选项），所以每条账号命令执行前都先查只读的 `cage agent call status`（`Store.cageAccountCommand`），环境就绪且外网放行才执行。环境未运行、正在启动、外网未放行或已暂停时，不再执行任何账号命令，只在弹窗里提示；每分钟的账号发现只查只读状态，就绪后当轮读取全部账号，不必等 `scheduleRefreshRetry` 的退避；到期续窗顺延一个重试间隔。单个账号自身的失败（环境正常）不影响其他账号。v1.3.1 只在命令失败后才检查，用户主动停掉的 Cage 会被下一次刷新重新启动。
- 读取分两种：完整刷新（启动、每 5 分钟、手动）读全部就绪账号；每分钟的账号发现只读账号列表和还没有读数的账号。同一时间只跑一轮，后来的请求等前一轮结束，再按它**实际读了哪些账号**判断要不要再跑：前一轮读了全部账号（完整刷新，或刚启动、一个账号都还没读过时的发现），就不重复。Cage 的每 5 分钟周期刷新暂只在交叉保活生效时进行（`claudeUsagePollEnabled`），从上一次任意完整刷新算起（`lastFullRefresh` / `periodicRefreshDue`）。v1.3.1 启动时会把每个账号读两遍：一是启动后第一个 tick 紧接着「立即拉取」又做了一次周期刷新；二是「立即拉取」先查 Codex，Codex 较慢时每分钟的发现会先开始读，完整刷新排在后面又读一遍。
- 可执行文件按真实路径调用（`CageClient.installedBinary`）：`~/.local/bin/cage` 是指向 `/Applications/Cage.app/Contents/Resources/cage` 的链接，而 cage 按自身路径找同目录的代理核心 `mihomo`。经链接拉起的 Cage 后台服务找不到它，之后每次启动环境都报「代理核心缺失」，直到后台服务从 App 内的路径重新拉起（`/Applications/Cage.app/Contents/Resources/cage restart`）。
- 登录有效期（`auth status`）读取成功后，每个账号 6 小时后再查（`cageLoginCheckInterval`）；读取失败（超时等）保留上次结果，15 分钟后重试（`cageLoginRetryInterval`）；因 Cage 环境未就绪而没执行的，环境恢复后立即补查。
- 额度由账号环境里的 Claude Code 读取：`-p --input-format stream-json` 加 `get_usage` 控制请求，不调用模型，返回的 `rate_limits` 就是 `/api/oauth/usage` 的响应体，直接用 `UsageResponse` 解码。不要改回 `claude-accounts.change` 或 Cage 的 `quota` 字段：那是 Cage 自己的缓存，可能是旧数据，过期窗口还会被丢弃。
- 不要把 Cage 账号的 token 读到 Mac 上、由本机发请求：那样会绕开该账号自己的出口节点。token 由 CLI 在环境内自行刷新。

## 构建与测试

```bash
# 生产代码直接参与测试，无文本替换、网络或推理请求
bash tests/run-cross-keepalive.sh

# 编译优化版本、组装资源、签名并验证；不退出旧实例、不安装
KA_VERIFY_ONLY=1 bash build-app.sh

# 覆盖 /Applications/KeepAliveBar.app 并启动
bash build-app.sh
```

`scripts/swift-sources.sh` 是构建和测试共用的文件清单：收集 `Sources/KeepAliveBar/<职责目录>/*.swift`。
新增文件应放在该层级；增加更深的目录时，需要同时更新清单。测试只排除 `App/KeepAliveBarApp.swift`，由 `tests/TestMain.swift` 提供入口，所有其他生产文件保持原样编译。

`tests/run-cross-keepalive.sh` 保留旧命令名称以兼容既有使用方式，现在执行全部 Swift 测试。
测试分为策略、展示、状态调度和设置依赖隔离；测试失败通过非零退出码报告。

## 此次拆分的行为边界

设置键、数据路径、应用标识、图标资源、API 地址、查询与保活节奏均保持原样。
此前发现的 HTTP 429 冷却问题没有在这次结构重构中修改；后续应在查询入口单独修复并验证。
`keepalive.sh`、`status.sh` 仍为独立后台模式，不读取本应用的自动排序设置。
