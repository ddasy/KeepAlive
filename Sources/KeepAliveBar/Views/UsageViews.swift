import SwiftUI

// MARK: - 弹窗界面
// 弹窗被拆成两块，方便悬停快照直接复用上半部分：
//   · UsageSections —— Claude / Codex / Antigravity 用量；主弹窗可排序，悬停快照只展示。
//   · ControlSections —— 开关、按钮、上次保活结果等“操作与诊断”。
// 主弹窗 = UsageSections + ControlSections；悬停快照 = UsageSections（见 SnapshotView）。
// 两者共用同一份渲染代码，改一处两边同步，绝不会出现“快照和弹窗对不上”。
struct UsageSections: View {
    @EnvironmentObject var s: Store
    var allowsReordering = false
    @State private var selectedKind: AIKind?

    var body: some View {
        let order = s.displayedOrder
        VStack(alignment: .leading, spacing: 12) {
            ForEach(order) { kind in
                if kind != order.first { Divider() }
                VStack(alignment: .leading, spacing: 12) {
                    sectionHeader(kind, order: order)
                    if s.claudeLocalEnabled { loginExpiryReminder(kind) }
                    switch kind {
                    case .codex:
                        if s.codexHasFiveHour {
                            codexRow("5 小时", s.codexPrimaryUsed, s.codexPrimaryReset, withDate: false, closed: s.codexWindowClosed,
                                     weeklyFull: s.codexWeeklyBlocked, weeklyReset: s.codexWeeklyReset,
                                     pending: s.codexPendingKeepalive)
                            codexRow("周限", s.codexWeeklyUsed, s.codexWeeklyReset, withDate: true)
                        } else {
                            // 套餐没有 5 小时窗口：只显示周限，保活状态挂在这一行上
                            codexRow("周限", s.codexWeeklyUsed, s.codexWeeklyReset, withDate: true, closed: s.codexWindowClosed,
                                     pending: s.codexWeeklyBlocked ? nil : s.codexPendingKeepalive)
                        }
                    case .claude:
                        if s.claudeLocalEnabled {
                            localClaudeRows
                        }
                        if s.claudeCageEnabled {
                            cageRows
                        }
                    case .antigravity:
                        AntigravityRows()
                    }
                }
            }
        }
        .onDisappear { selectedKind = nil }
        .onChange(of: s.automaticSorting) { _ in selectedKind = nil }
    }

    @ViewBuilder private var localClaudeRows: some View {
        VStack(alignment: .leading, spacing: s.claudeCageEnabled ? 5 : 12) {
            if s.claudeCageEnabled {
                HStack {
                    Text("本地配置").font(.subheadline.bold()).lineLimit(1)
                    Spacer()
                    if let deadline = s.claudeLoginExpiresAt {
                        Text("登录到期 \(s.localMDHM(deadline))")
                            .font(.caption2)
                            .foregroundStyle(deadline <= s.now ? Color.red : (LoginExpiry.needsReminder(deadline, now: s.now) ? Color.orange : Color.secondary))
                            .fixedSize()
                    }
                }
            }
            usageRow("5 小时", s.fivePct, s.fiveReset, weeklyFull: s.claudeLocalWeeklyBlocked, weeklyReset: s.sevenReset,
                     pending: s.claudePendingKeepalive)
            usageRow("周限", s.sevenPct, s.sevenReset, weekly: true)
            if s.opusPct != nil { usageRow("周 · Opus", s.opusPct, s.opusReset, weekly: true) }
            if s.sonnetPct != nil { usageRow("周 · Sonnet", s.sonnetPct, s.sonnetReset, weekly: true) }
        }
    }

    @ViewBuilder private var cageRows: some View {
        if let error = s.cageError {
            Text(error).font(.caption).foregroundStyle(.orange)
        } else if let notice = s.cageEnvironmentNotice {
            Text(notice).font(.caption).foregroundStyle(.orange)
        }
        if s.cageError == nil, s.cageAccounts.isEmpty {
            Text(s.cageRosterLoaded ? "Cage 中暂无账号" : (s.paused ? "已暂停查询" : "正在读取 Cage 账号…"))
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(s.cageAccounts) { row in
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(row.title).font(.subheadline.bold()).lineLimit(1).help(row.name ?? row.title)
                    Spacer()
                    if let deadline = s.cageLoginDeadlines[row.id] {
                        Text("登录到期 \(s.localMDHM(deadline))")
                            .font(.caption2)
                            .foregroundStyle(LoginExpiry.needsReminder(deadline, now: s.now) ? Color.orange : Color.secondary)
                            .fixedSize()
                    }
                }
                let usage = s.cageUsage[row.id]
                usageRow("5 小时", usage?.fivePct, usage?.fiveReset,
                         weeklyFull: s.cageWeeklyBlocked(row.id), weeklyReset: usage?.sevenReset,
                         pending: s.cagePendingKeepalive(row))
                usageRow("周限", usage?.sevenPct, usage?.sevenReset, weekly: true)
                if usage?.opusPct != nil { usageRow("周 · Opus", usage?.opusPct, usage?.opusReset, weekly: true) }
                if usage?.sonnetPct != nil { usageRow("周 · Sonnet", usage?.sonnetPct, usage?.sonnetReset, weekly: true) }
                if let error = s.cageErrors[row.id] {
                    Text(error).font(.caption2).foregroundStyle(.orange)
                } else if !row.ready {
                    Text("Cage 账号尚未就绪").font(.caption2).foregroundStyle(.secondary)
                } else if usage == nil {
                    Text(s.paused ? "已暂停查询" : "正在查询额度…").font(.caption2).foregroundStyle(.secondary)
                }
                if let refreshed = usage?.refreshedAt {
                    Text("查询于 \(s.localMDHM(refreshed))").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func isReordering(_ kind: AIKind) -> Bool {
        allowsReordering && selectedKind == kind
    }

    @ViewBuilder
    private func headerDetail(_ kind: AIKind) -> some View {
        switch kind {
        case .claude:
            if s.claudeLocalEnabled && s.claudeCageEnabled {
                Text("本地 + Cage · \(s.cageAccounts.count) 个账号").font(.caption2).foregroundStyle(.secondary)
            } else if s.claudeCageEnabled {
                Text("Cage · \(s.cageAccounts.count) 个账号").font(.caption2).foregroundStyle(.secondary)
            } else if let deadline = s.claudeLoginExpiresAt {
                Text("登录到期 \(s.localMDHM(deadline))")
                    .font(.caption2)
                    .foregroundStyle(deadline <= s.now ? Color.red : (LoginExpiry.needsReminder(deadline, now: s.now) ? Color.orange : Color.secondary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .help("登录到期：\(s.formattedTime(deadline, format: "yyyy-MM-dd HH:mm"))")
            }
        case .antigravity:
            AntigravityStatusLabel()
        case .codex:
            EmptyView()
        }
    }

    @ViewBuilder
    private func loginExpiryReminder(_ kind: AIKind) -> some View {
        if kind == .claude, !isReordering(kind), let deadline = s.claudeLoginExpiresAt,
           LoginExpiry.needsReminder(deadline, now: s.now) {
            Text(deadline <= s.now
                 ? "⚠︎ \(s.claudeCageEnabled ? "本地" : "")登录续期截止时间已过，请在 Claude Code 执行 /login"
                 : "⚠︎ \(s.claudeCageEnabled ? "本地" : "")剩余 \(Store.dhm(deadline.timeIntervalSince(s.now)))，请在到期前执行 /login")
                .font(.caption2)
                .foregroundStyle(deadline <= s.now ? Color.red : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sectionHeader(_ kind: AIKind, order: [AIKind]) -> some View {
        let title = kind.title
        let index = order.firstIndex(of: kind) ?? 0
        return HStack(spacing: 6) {
            if allowsReordering {
                Button {
                    selectedKind = selectedKind == kind ? nil : kind
                } label: {
                    Text(title).font(.headline).fixedSize()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(s.automaticSorting
                      ? "点击临时调整 \(title) 的位置，任一 AI 的 5 小时窗口到期后恢复自动排序"
                      : "点击调整 \(title) 的位置")
                .accessibilityLabel("\(title)，调整顺序")
            } else {
                Text(title).font(.headline).fixedSize()
            }
            Spacer(minLength: 6)
            if isReordering(kind) {
                moveButton(kind, up: true, enabled: index > 0)
                moveButton(kind, up: false, enabled: index < order.count - 1)
            } else {
                headerDetail(kind)
            }
        }
    }

    private func moveButton(_ kind: AIKind, up: Bool, enabled: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                s.moveDisplayed(kind, up: up)
                selectedKind = nil
            }
        } label: {
            Image(systemName: up ? "chevron.up" : "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help("将 \(kind.title)\(up ? "上移" : "下移")")
        .accessibilityLabel("将 \(kind.title)\(up ? "上移" : "下移")")
    }

    // weeklyFull：周限已用尽，5 小时行按 100% 显示并说明周重置时刻（见 Store.fiveHourShown）。
    // pending：窗口已到期，说明下一次保活（预计激活时间），代替「重置 —」。
    @ViewBuilder
    func usageRow(_ title: String, _ used: Double?, _ reset: Date?, weekly: Bool = false,
                  weeklyFull: Bool = false, weeklyReset: Date? = nil, pending: PendingKeepalive? = nil) -> some View {
        let pct = Store.fiveHourShown(used, weeklyFull: weeklyFull)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline).bold()
                Spacer()
                Text(pct == nil ? "—" : "\(Int(pct!.rounded()))%")
                    .font(.subheadline).foregroundStyle(sevColor(pct))
            }
            UsageBar(value: (pct ?? 0) / 100, color: sevColor(pct))
            Text(weeklyFull ? s.weeklyFullInfo(weeklyReset)
                 : pending.map(s.pendingKeepaliveInfo)
                    ?? (weekly ? s.weeklyResetInfo(reset, s.now) : s.resetInfo(reset, s.now)))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    // Codex 行：已用百分比 + 重置时间（withDate=true 时带日期，如 7月8日 04:59）。
    // 口径与上面 Claude 的 usageRow 保持一致：数字＝已用，进度条＝已用比例。
    @ViewBuilder
    func codexRow(_ title: String, _ used: Double?, _ reset: Date?, withDate: Bool,
                  closed: Bool = false, weeklyFull: Bool = false, weeklyReset: Date? = nil,
                  pending: PendingKeepalive? = nil) -> some View {
        let rolledOff = reset.map { $0 <= s.now } ?? false
        let usedNow = weeklyFull ? 100 : (rolledOff ? 0 : (used ?? 0))
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline).bold()
                Spacer()
                Text(used == nil && !weeklyFull ? "—" : "\(Int(usedNow.rounded()))%")
                    .font(.subheadline).foregroundStyle(sevColor(usedNow))
            }
            UsageBar(value: usedNow / 100, color: sevColor(usedNow))
            if weeklyFull {
                Text(s.weeklyFullInfo(weeklyReset)).font(.caption2).foregroundStyle(.secondary)
            } else if let pending {
                Text(s.pendingKeepaliveInfo(pending)).font(.caption2).foregroundStyle(.secondary)
            } else if closed {
                // wham/usage 说得很明确：当前没有活动窗口（reset_at 还在随时间滚动）
                Text("当前无活动窗口，下次保活将开启新窗口").font(.caption2).foregroundStyle(.secondary)
            } else if rolledOff {
                Text("已重置（快照过期，无实时数据）").font(.caption2).foregroundStyle(.secondary)
            } else if let r = reset {
                Text(withDate ? s.weeklyResetInfo(r, s.now) : s.resetInfo(r, s.now))
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("暂无快照").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// Antigravity 区块内容：按组显示（Gemini / Claude），每组下是「5小时 / 周限」两行。
// 数字与进度条都是“已用”，与 Claude/Codex 区块口径一致。标题与排序由 UsageSections 统一处理。
struct AntigravityRows: View {
    @EnvironmentObject var s: Store

    private var groups: [String] {
        var seen: [String] = []
        for quota in s.antigravityQuotas where !seen.contains(quota.group) { seen.append(quota.group) }
        return seen
    }

    var body: some View {
        if s.antigravityQuotas.isEmpty {
            Text(s.antigravityQuerying ? "正在查询额度…" : (s.antigravityError ?? "暂无数据"))
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(group)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(s.antigravityQuotas.filter { $0.group == group }) { quota in
                        row(quota)
                    }
                }
            }
        }
    }

    // 每组的 5 小时行跟随本组周限：周限用尽时按 100% 显示，直到周重置。
    private func row(_ quota: AntigravityQuota) -> some View {
        let rolledOff = quota.resetsAt.map { $0 <= s.now } ?? false
        let weeklyFull = quota.window == .fiveHour && s.antigravityGroupWeeklyBlocked(quota.group)
        let used = weeklyFull ? 100 : (rolledOff ? 0 : (quota.usedPercent ?? 0))
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(quota.window.label).font(.subheadline).bold()
                Spacer()
                Text(quota.usedPercent == nil && !weeklyFull ? "—" : "\(Int(used.rounded()))%")
                    .font(.subheadline).foregroundStyle(sevColor(used))
            }
            UsageBar(value: used / 100, color: sevColor(used))
            Text(resetText(quota, rolledOff: rolledOff, weeklyFull: weeklyFull))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func resetText(_ quota: AntigravityQuota, rolledOff: Bool, weeklyFull: Bool) -> String {
        if weeklyFull { return s.weeklyFullInfo(s.antigravityGroupWeeklyReset(quota.group)) }
        if let pending = s.antigravityPendingKeepalive(quota) { return s.pendingKeepaliveInfo(pending) }
        guard let reset = quota.resetsAt else { return "尚未开始计时" }
        if rolledOff { return "已重置（等待下次查询）" }
        return quota.window == .fiveHour ? s.resetInfo(reset, s.now) : s.weeklyResetInfo(reset, s.now)
    }
}

struct AntigravityStatusLabel: View {
    @EnvironmentObject var s: Store

    var body: some View {
        // 平时不显示（与 Codex 一致）；只有查询失败、下面显示的是旧数据时才提示。
        if let error = s.antigravityError, !s.antigravityQuotas.isEmpty {
            Text("查询失败")
                .font(.caption2).foregroundStyle(.orange).lineLimit(1)
                .help(s.antigravityQueriedAt.map { "\(error)；下方为 \(s.localHM($0)) 的数据" } ?? error)
        }
    }
}
