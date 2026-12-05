import Foundation

extension Store {
    var anyKeepaliveActing: Bool {
        acting || busyFiring || codexActing || antigravityActing || awaitingCageAnchors || awaitingCrossUsage
    }

    // 交叉保活按周限决定参与方（见 crossParticipants），所以要先知道各方周限：启动后，开启保活的
    // Codex / Antigravity 读完第一次额度（成功或失败均可）之前谁都不发送，免得周限未知时按多一方的间隔提前开火。
    // Cage 账号由 awaitingCageAnchors 把关；本地 Claude 在发送前会先联网刷新。
    var awaitingCrossUsage: Bool {
        guard crossKeepaliveEnabled, !paused else { return false }
        if codexAutoEnabled && !codexUsageReadOnce { return true }
        return antigravityAutoEnabled && antigravityAvailable && antigravityQueriedAt == nil && antigravityError == nil
    }

    // 由 tick 和每次额度查询后调用。纯本地判断：依据最近的额度快照，有组的 5h 窗口未开始或已到期才动手。
    func maybeActAntigravity() {
        guard antigravityAutoEnabled, antigravityAvailable, !paused, !anyKeepaliveActing, !keepaliveWaitsForPoll else { return }
        if antigravityWeeklyBlocked {
            if antigravityWeeklyBlockLoggedAt.map({ Date().timeIntervalSince($0) >= 3600 }) ?? true {
                antigravityWeeklyBlockLoggedAt = Date()
                log("ANTIGRAVITY skip: 各组周限均已用尽 → 暂不保活")
            }
            return
        }
        guard antigravityIsDue else { return }
        let current = Date()
        if let attempt = antigravityLastAttempt, current.timeIntervalSince(attempt) < antigravityRetryIntervalSec { return }
        guard !crossYieldsPriority(.antigravity), crossAllowsFire(.antigravity) else { return }
        Task { await fireAntigravity() }
    }

    // 先重新查询确认（用户可能已自己开了窗口），再给仍需开窗的每个组发一条 Reply OK，
    // 删除产生的会话，最后回读额度自证新窗口已开出。失败按 antigravityRetryIntervalSec 重试。
    func fireAntigravity() async {
        guard antigravityAutoEnabled, !paused, !anyKeepaliveActing, let bin = antigravityBin else { return }
        antigravityActing = true
        defer { antigravityActing = false }
        let attempt = Date()
        antigravityLastAttempt = attempt
        preferences.set(attempt.timeIntervalSince1970, forKey: "antigravityLastAttempt")

        guard await queryAntigravityUsage() else {
            antigravityLastFireFailed = true
            antigravityLastFireResult = "Antigravity 保活暂缓：\(antigravityError ?? "额度查询失败")，约 3 分钟后重试"
            log("ANTIGRAVITY FIRE 暂缓：额度查询失败（\(antigravityError ?? "未知")）")
            return
        }
        let groups = antigravityGroupsNeedingWindow(buffer: 0)
        guard !groups.isEmpty else {
            log("ANTIGRAVITY 窗口已（重新）激活 → 跳过保活")
            return
        }
        guard antigravityAutoEnabled, !paused, !crossYieldsPriority(.antigravity), crossAllowsFire(.antigravity) else { return }

        let env = baseEnv()
        var sent: [String] = []
        var failures: [String] = []
        for group in groups {
            guard let model = AntigravityUsage.keepaliveModel(forGroup: group) else {
                failures.append("\(group) 无保活模型")
                continue
            }
            log("ANTIGRAVITY FIRE start: agy -p 'Reply OK' --model \(model)（\(group) 组）")
            let r = await Self.runAgy(bin, ["-p", "Reply OK", "--model", model, "--output-format", "json",
                                            "--disable-slash-commands"], env: env, timeout: 120)
            let result = AntigravityUsage.parsePrompt(r.output)
            if let id = result?.conversation_id, !id.isEmpty {
                // 保活会话没有保留价值，删掉免得堆在 agy 的会话列表里。删除失败不影响保活结果。
                let clean = await Self.runAgy(bin, ["conversations", "clean", "--yes", id], env: env, timeout: 60)
                if clean.code != 0 { log("ANTIGRAVITY 删除保活会话失败 rc=\(clean.code) id=\(id)") }
            }
            if r.code == 0, result?.status == "SUCCESS" {
                sent.append(group)
            } else {
                let reason = r.timedOut ? "超时" : "rc=\(r.code)"
                failures.append("\(group) \(reason)")
                log("ANTIGRAVITY FIRE \(group) 失败 \(reason): \(String(r.output.prefix(160)))")
            }
        }

        // 自证：回读额度，确认发送过的组都出现了未来的 5h 重置时刻。
        var confirmed: [String] = []
        if !sent.isEmpty {
            for wait in [3, 10, 20] as [UInt64] {
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                guard await queryAntigravityUsage() else { continue }
                let open = Set(antigravityFiveHourQuotas.filter { ($0.resetsAt ?? .distantPast) > Date() }.map(\.group))
                confirmed = sent.filter(open.contains)
                if confirmed.count == sent.count { break }
            }
        }
        let unconfirmed = sent.filter { !confirmed.contains($0) }
        failures += unconfirmed.map { "\($0) 未见新窗口" }

        if !confirmed.isEmpty {
            let stamp = Date()
            antigravityLastFire = stamp
            preferences.set(stamp.timeIntervalSince1970, forKey: "antigravityLastFire")
        }
        if failures.isEmpty {
            antigravityLastFireFailed = false
            antigravityLastFireResult = "Antigravity 保活成功（\(confirmed.joined(separator: "、"))）"
            antigravityLastFireResultReset = antigravityFiveHourQuotas
                .filter { confirmed.contains($0.group) }.compactMap(\.resetsAt).max()
            log("ANTIGRAVITY FIRED -> \(confirmed.joined(separator: ",")) 新窗口 reset=\(fmt(antigravityLastFireResultReset))")
        } else {
            antigravityLastFireFailed = true
            antigravityLastFireResult = "Antigravity 保活失败：\(failures.joined(separator: "；"))，约 3 分钟后重试"
            log("ANTIGRAVITY FIRE 未完成：成功 \(confirmed) 失败 \(failures)")
        }
    }
}
