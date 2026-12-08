import SwiftUI
import AppKit

// 卡片式开关：不再使用系统滑轨。整张卡片/整行都是点击区域，开启时以轻量强调色和勾选标记反馈。
// 仍然只修改传入的 Binding，具体副作用（例如 SMAppService）继续由 Binding 的 setter 负责。
struct ToggleCheckmark: View {
    let isOn: Bool
    var compact = false

    var body: some View {
        ZStack {
            Circle()
                .fill(isOn ? Color.accentColor : Color.primary.opacity(0.055))
            Circle()
                .strokeBorder(isOn ? Color.accentColor : Color.secondary.opacity(0.28), lineWidth: 1)
            if isOn {
                Image(systemName: "checkmark")
                    .font(.system(size: compact ? 8 : 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: compact ? 18 : 22, height: compact ? 18 : 22)
    }
}

// 保活卡片：三款并排，图标与菜单栏同源。开启＝强调色底 + 右上角小勾；关闭＝图标置灰。
// 整张卡片是点击区域，只修改传入的 Binding。
struct KeepAliveToggleCard: View {
    let kind: AIKind
    @Binding var isOn: Bool
    var help: String? = nil

    private var icon: NSImage? {
        switch kind {
        case .claude: return MenuBarArtwork.clawd
        case .codex: return MenuBarArtwork.codex
        case .antigravity: return MenuBarArtwork.antigravity
        }
    }

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { isOn.toggle() }
        } label: {
            VStack(spacing: 6) {
                Group {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Text(kind.mark).font(.caption.weight(.bold).monospaced())
                    }
                }
                .frame(width: 26, height: 22)
                .saturation(isOn ? 1 : 0)
                .opacity(isOn ? 1 : 0.45)

                VStack(spacing: 1) {
                    Text(kind.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isOn ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(isOn ? "保活中" : "已关闭")
                        .font(.caption2)
                        .foregroundStyle(isOn ? Color.accentColor : Color.secondary.opacity(0.8))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.15), lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                if isOn {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(5)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help ?? "\(kind.title) 保活：\(isOn ? "已开启，点击关闭" : "已关闭，点击开启")")
        .accessibilityLabel("\(kind.title) 保活")
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}

struct SettingsToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { isOn.toggle() }
        } label: {
            HStack(spacing: 10) {
                Text(title).font(.caption)
                Spacer()
                ToggleCheckmark(isOn: isOn, compact: true)
            }
            .padding(.horizontal, 11)
            .frame(height: 42)
            .background(isOn ? Color.accentColor.opacity(0.055) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}

// 首页仅显示快捷操作和错误；保活记录与一般状态放在设置中。
struct ControlSections: View {
    @EnvironmentObject var s: Store
    var settingsExpanded: Bool
    var openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FeatureControls(hidden: false)

            HStack(spacing: 8) {
                Button(s.paused ? "恢复" : "暂停") { s.togglePause() }
                Button("刷新") { s.refreshNow() }.disabled(s.paused)
                Button("设置", action: openSettings)
                .accessibilityLabel(settingsExpanded ? "收起设置" : "展开设置")
                .accessibilityValue(settingsExpanded ? "已展开" : "已收起")
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }

            if s.claudeLocalEnabled, s.lastFireFailed, !s.lastFireResult.isEmpty {
                Text(s.lastFireResult).font(.caption2).foregroundStyle(.red)
            }
            if s.codexAutoEnabled, !s.codexWeeklyBlocked, s.codexLastFireFailed, !s.codexLastFireResult.isEmpty {
                Text(s.codexLastFireResult).font(.caption2).foregroundStyle(.red)
            }
            if s.antigravityAutoEnabled, s.antigravityLastFireFailed, !s.antigravityLastFireResult.isEmpty {
                Text(s.antigravityLastFireResult).font(.caption2).foregroundStyle(.red)
            }
            if let e = s.lastError, s.claudeLocalEnabled || !e.hasPrefix("Claude") {
                Text(e).font(.caption2).foregroundStyle(.red)
            }
        }
    }
}

struct FeatureControls: View {
    @EnvironmentObject var s: Store
    var hidden: Bool

    private func includes(_ control: MenuControl) -> Bool {
        s.menuControls(hidden: hidden).contains(control)
    }

    // 本机没有 agy 时不显示 Antigravity 卡片。
    private var showsAntigravityCard: Bool {
        includes(.antigravity) && s.antigravityAvailable
    }

    private var centerText: String { "居中（约 \(Store.dhm(s.crossCenterMinutes * 60))）" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if includes(.claude) || includes(.codex) || showsAntigravityCard || includes(.cross) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("保活")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    HStack(spacing: 8) {
                        if includes(.claude) {
                            KeepAliveToggleCard(kind: .claude, isOn: $s.claudeAutoEnabled)
                        }
                        if includes(.codex) {
                            KeepAliveToggleCard(kind: .codex, isOn: $s.codexAutoEnabled)
                        }
                        if showsAntigravityCard {
                            KeepAliveToggleCard(kind: .antigravity, isOn: $s.antigravityAutoEnabled,
                                                help: "Antigravity 保活：只开 Gemini 组的 5 小时窗口（用 Gemini 3.8 Flash Low 发一条 Reply OK，随后删除会话）；Claude 组不保活")
                        }
                    }
                    if includes(.cross) {
                        HStack(spacing: 10) {
                            Text("交叉保活").font(.caption)
                                .help("每个 Cage Claude 账号单独参与。居中模式按参与窗口数平分 5 小时，4 个窗口的目标间隔为 1 小时 15 分钟。")
                            Spacer(minLength: 0)
                            Menu {
                                Button {
                                    s.crossCentered = true
                                } label: {
                                    if s.crossCentered {
                                        Label(centerText, systemImage: "checkmark")
                                    } else {
                                        Text(centerText)
                                    }
                                }
                                Divider()
                                ForEach(Array(stride(from: min(30, Int(s.crossMaxIntervalMinutes)), through: Int(s.crossMaxIntervalMinutes), by: 5)), id: \.self) { minutes in
                                    Button {
                                        s.crossCentered = false
                                        s.crossIntervalMinutes = Double(minutes)
                                    } label: {
                                        if !s.crossCentered && Int(s.effectiveCrossIntervalMinutes) == minutes {
                                            Label("\(minutes) 分钟", systemImage: "checkmark")
                                        } else {
                                            Text("\(minutes) 分钟")
                                        }
                                    }
                                }
                            } label: {
                                Text(s.crossCentered ? "居中" : "间隔＞\(Int(s.effectiveCrossIntervalMinutes)) 分钟")
                                    .font(.caption)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .accessibilityLabel("交叉保活间隔")
                            .accessibilityValue(s.crossCentered ? centerText : "大于 \(Int(s.effectiveCrossIntervalMinutes)) 分钟")
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    s.crossKeepaliveEnabled.toggle()
                                }
                            } label: {
                                ToggleCheckmark(isOn: s.crossKeepaliveEnabled, compact: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("交叉保活")
                            .accessibilityValue(s.crossKeepaliveEnabled ? "已开启" : "已关闭")
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 42)
                        .background(s.crossKeepaliveEnabled ? Color.accentColor.opacity(0.055) : Color.clear)
                    }
                }

            }
            if [.login, .query, .sort, .countdown].contains(where: includes) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("应用")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    VStack(spacing: 0) {
                        if includes(.login) {
                            SettingsToggleRow(
                                title: "开机自启",
                                isOn: Binding(
                                    get: { s.launchAtLogin },
                                    set: { s.setLaunchAtLogin($0) }
                                ))
                        }
                        if includes(.query) { SettingsToggleRow(title: "自动查询", isOn: $s.autoQueryOnOpen) }
                        if includes(.sort) {
                            SettingsToggleRow(title: "自动排序", isOn: $s.automaticSorting)
                                .help("优先显示 5 小时内较早到期的 AI；用满后切换到仍有额度的 AI。开启时也可点标题临时调整顺序，任一 AI 的 5 小时窗口到期后恢复自动排序。关闭后恢复手动顺序。")
                        }
                        if includes(.countdown) { SettingsToggleRow(title: "隐藏倒计时", isOn: $s.hideCountdown) }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

            }
        }
    }
}

struct AppSettingsView: View {
    @EnvironmentObject var s: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Claude 来源").font(.headline)
            VStack(spacing: 0) {
                SettingsToggleRow(
                    title: "本地配置",
                    isOn: Binding(
                        get: { s.claudeLocalEnabled },
                        set: { s.setClaudeSource(.local, enabled: $0) }))
                SettingsToggleRow(
                    title: "Cage 配置",
                    isOn: Binding(
                        get: { s.claudeCageEnabled },
                        set: { s.setClaudeSource(.cage, enabled: $0) }))
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text("可同时开启本地与 Cage 账号；至少保留一项。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("时间显示").font(.headline)
            Picker("时区", selection: $s.timeZoneSelection) {
                Text("跟随系统").tag(DisplayTimeZone.system)
                ForEach(DisplayTimeZone.offsets, id: \.self) { minutes in
                    Text(DisplayTimeZone.label(String(minutes))).tag(String(minutes))
                }
            }
            .pickerStyle(.menu)
            Text("菜单栏、重置、刷新与保活记录统一使用此时区。固定 UTC 偏移不随夏令时变化。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            if !s.menuControls(hidden: true).isEmpty {
                Text("已隐藏的控件").font(.headline)
                FeatureControls(hidden: true)
                Divider()
            }
            Text("控件显示").font(.headline)
            Text("勾选后在上方显示；取消勾选则移入已隐藏的控件，不会关闭功能。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(MenuControl.allCases) { control in
                    SettingsToggleRow(
                        title: control.title,
                        isOn: Binding(
                            get: { s.showsMenuControl(control) },
                            set: { s.setMenuControl(control, visible: $0) }))
                        .accessibilityLabel(control.title + "在首页显示")
                        .accessibilityValue(s.showsMenuControl(control) ? "已显示" : "已隐藏")
                }
            }
            Divider()
            if !s.crossKeepaliveEnabled {
                KeepaliveActivitySection()
                Divider()
            }
            Text("菜单栏进度条").font(.headline)
            Text("颜色深度越高，颜色越浓；0% 为透明。")
                .font(.caption).foregroundStyle(.secondary)
            opacitySlider("填充色", value: $s.menuBarFillOpacity)
            opacitySlider("底色", value: $s.menuBarTrackOpacity)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(s.menuBarTrackOpacity))
                Capsule().fill(Color.green.opacity(s.menuBarFillOpacity)).frame(width: 140)
            }
            .frame(height: 4)
            .accessibilityLabel("进度条颜色预览，已用约一半")
            Button("恢复默认深度") {
                s.menuBarFillOpacity = 1
                s.menuBarTrackOpacity = 0.22
            }
        }
    }

    private func opacitySlider(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.caption)
            Slider(value: value, in: 0...1, step: 0.01)
                .accessibilityLabel(title + "颜色深度")
        }
    }
}

struct KeepaliveActivitySection: View {
    @EnvironmentObject var s: Store

    // 只在“被周限拦下”时给一行说明——否则用户会以为保活坏了。平时不占位。
    var blockedText: String? {
        if s.paused { return "已暂停（点“恢复”继续监控与续窗）" }
        // 与交叉保活使用同一份判断：每个 Cage 账号单独列出。
        let who = s.keepaliveMembers.filter(\.weeklyBlocked).map(\.title)
        guard !who.isEmpty else { return nil }
        let cross = s.crossKeepaliveEnabled ? "，也不计入交叉保活" : ""
        return "\(who.joined(separator: " / ")) 周限已用尽，暂不保活\(cross)（周重置后自动恢复）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let text = blockedText {
                Text(text).font(.caption).foregroundStyle(.secondary)
            }
            if s.busyFiring || s.antigravityActing {
                Text("保活中…").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(s.displayedOrder) { kind in
                let title = kind.title
                let lastFire = s.lastFireDate(kind)
                let result = s.fireResultText(kind)
                if let lastFire {
                    Text("上次 \(title) 保活：\(s.localMDHM(lastFire))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !result.isEmpty {
                    Text(result).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if AIKind.allCases.allSatisfy({ s.lastFireDate($0) == nil && s.fireResultText($0).isEmpty }) {
                Text("暂无保活记录").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// 开启交叉保活后，时间摘要始终留在用量下方，不受快捷开关是否隐藏影响。
struct CrossKeepaliveTimingView: View {
    @EnvironmentObject var s: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("交叉保活", systemImage: "clock.arrow.2.circlepath")
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                Text(s.crossCentered ? "居中 · \(s.crossParticipants.count) 个窗口 ≈\(Store.hhmm(s.crossCenterMinutes * 60))" : "间隔＞\(Int(s.effectiveCrossIntervalMinutes)) 分钟")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text(s.crossStatus)
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            Divider()
            KeepaliveActivitySection()
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.055)))
    }
}
