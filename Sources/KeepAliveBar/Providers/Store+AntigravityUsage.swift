import Foundation

extension Store {
    var antigravityBin: String? {
        [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // 后台定时/打开弹窗/手动刷新用：minInterval 内查过就跳过（手动刷新传 0）。
    func refreshAntigravityUsage(minInterval: TimeInterval) {
        guard antigravityBin != nil else {
            antigravityAvailable = false
            return
        }
        antigravityAvailable = true
        guard antigravityQueryTask == nil else { return }
        if let last = lastAntigravityPoll, Date().timeIntervalSince(last) < minInterval { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.queryAntigravityUsage()
            self.maybeActAntigravity()
        }
    }

    // 查询一次额度并更新状态，成功返回 true。单飞：已有查询在跑时等它的结果，不再另起一个 agy。
    // agy 每次约 14 秒，在后台线程运行，不阻塞 Claude/Codex。
    func queryAntigravityUsage() async -> Bool {
        if let running = antigravityQueryTask { return await running.value }
        guard let bin = antigravityBin else {
            antigravityAvailable = false
            return false
        }
        antigravityAvailable = true
        lastAntigravityPoll = Date()
        antigravityQuerying = true
        let env = baseEnv()
        let task = Task<Bool, Never> { [weak self] in
            let result = await Self.runAgy(bin, ["-p", "/usage", "--output-format", "json"], env: env, timeout: 60)
            guard let self else { return false }
            return self.applyAntigravityResult(output: result.output, code: result.code, timedOut: result.timedOut)
        }
        antigravityQueryTask = task
        let ok = await task.value
        antigravityQueryTask = nil
        return ok
    }

    // 在一次性临时目录里运行 agy：钥匙串责任脱钩、stdout 写文件、超时强杀。目录用完即删。
    nonisolated static func runAgy(_ bin: String, _ args: [String], env: [String: String],
                                   timeout: TimeInterval) async -> (output: String, code: Int32, timedOut: Bool) {
        await Task.detached {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("KeepAliveBar-\(UUID().uuidString)", isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)) != nil else {
                return ("", -1, false)
            }
            defer { try? FileManager.default.removeItem(at: directory) }
            let outputPath = directory.appendingPathComponent("out.json").path
            let result = Shell.runDisclaimedToFile(bin, args, env: env, cwd: directory.path,
                                                   stdoutPath: outputPath, timeout: timeout)
            let output = (try? String(contentsOfFile: outputPath, encoding: .utf8)) ?? ""
            return (output, result.code, result.timedOut)
        }.value
    }

    @discardableResult
    func applyAntigravityResult(output: String, code: Int32, timedOut: Bool) -> Bool {
        antigravityQuerying = false
        let previousError = antigravityError
        if code == 0, let quotas = AntigravityUsage.parse(output) {
            // 首次成功、从失败恢复、或额度变化时才记日志，避免每次查询刷一行相同内容。
            // 测试（monitoring: false）不写真实日志。
            if monitoringEnabled, previousError != nil || antigravityQuotas != quotas { logAntigravity(quotas) }
            antigravityQuotas = quotas
            antigravityQueriedAt = Date()
            antigravityError = nil
            updateAntigravityCrossAnchor()
            return true
        }
        let reason: String
        if timedOut {
            reason = "查询超时"
        } else if code == 2 {
            reason = "当前登录方式没有账号额度"   // agy 用 GEMINI_API_KEY 登录时 /usage 退出码为 2
        } else if code != 0 {
            reason = "agy 退出码 \(code)，可能需要在终端运行 agy 重新登录"
        } else {
            reason = "无法解析额度数据"
        }
        antigravityError = reason
        if previousError != reason, monitoringEnabled { log("ANTIGRAVITY usage failed: \(reason)") }
        return false
    }

    private func logAntigravity(_ quotas: [AntigravityQuota]) {
        let summary = quotas.map { "\($0.title)=\(pctStr($0.usedPercent))" }.joined(separator: " ")
        log("ANTIGRAVITY usage ok \(summary)")
    }

    // MARK: 窗口状态（由最近一次额度快照推出）

    // 保活管理的 5h 窗口：只含有保活模型的组（目前只有 Gemini）。Claude 组只显示额度。
    var antigravityFiveHourQuotas: [AntigravityQuota] {
        antigravityQuotas.filter { $0.window == .fiveHour && AntigravityUsage.keepaliveModel(forGroup: $0.group) != nil }
    }

    // 某组的周限是否已用尽（周重置前不再给该组保活）。
    func antigravityGroupWeeklyBlocked(_ group: String) -> Bool {
        guard let weekly = antigravityQuotas.first(where: { $0.group == group && $0.window == .weekly }) else { return false }
        return Store.weeklyBlocked(weekly.usedPercent, weekly.resetsAt, now)
    }

    func antigravityGroupWeeklyReset(_ group: String) -> Date? {
        antigravityQuotas.first { $0.group == group && $0.window == .weekly }?.resetsAt
    }

    // 所有组的周限都用尽 → 整个 Antigravity 暂停保活。
    var antigravityWeeklyBlocked: Bool {
        let groups = Set(antigravityFiveHourQuotas.map(\.group))
        return !groups.isEmpty && groups.allSatisfy(antigravityGroupWeeklyBlocked)
    }

    // 需要开窗的组：有已知快照、5h 窗口未开始计时或已到期 buffer 秒以上，且周限未满。
    func antigravityGroupsNeedingWindow(buffer: TimeInterval) -> [String] {
        let current = Date()
        return antigravityFiveHourQuotas.filter { quota in
            guard !antigravityGroupWeeklyBlocked(quota.group) else { return false }
            guard let reset = quota.resetsAt else { return true }
            return current.timeIntervalSince(reset) >= buffer
        }.map(\.group)
    }

    // 菜单栏/排序用的“下一次到期”：保活组 5h 结束时刻中最早的一个。
    var antigravityWindowEnd: Date? {
        antigravityFiveHourQuotas.compactMap(\.resetsAt).min()
    }

    // 有组的 5h 窗口尚未开始计时（接口给 1970 占位）→ 相当于 Codex 的“当前无活动窗口”。
    var antigravityWindowClosed: Bool {
        antigravityFiveHourQuotas.contains { $0.resetsAt == nil }
    }

    var antigravityIsDue: Bool {
        !antigravityGroupsNeedingWindow(buffer: antigravityBufferSec).isEmpty
    }

    // 菜单栏填充：保活组 5h 用量取最大值（已过期的按 0 计，周限用尽的按 100 计），与卡片显示口径一致。
    // 只用于显示，保活判断不读它。
    var antigravityFiveHourUsed: Double? {
        let values = antigravityFiveHourQuotas.compactMap { quota -> Double? in
            if antigravityGroupWeeklyBlocked(quota.group) { return 100 }
            if let reset = quota.resetsAt, reset <= now { return 0 }
            return quota.usedPercent
        }
        return values.max()
    }

    // 交叉保活锚点：取保活组仍在未来的 5h 结束时刻中最晚的一个；没有未来值时保留旧锚点。
    func updateAntigravityCrossAnchor() {
        guard let end = antigravityFiveHourQuotas.compactMap(\.resetsAt).filter({ $0 > Date() }).max(),
              end != antigravityCrossWindowEnd else { return }
        antigravityCrossWindowEnd = end
        preferences.set(end.timeIntervalSince1970, forKey: "antigravityCrossWindowEnd")
    }
}
