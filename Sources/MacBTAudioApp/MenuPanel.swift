import AppKit
import MacBTAudioCore
import SwiftUI

extension MenuModel.SyncState {
    var title: String {
        switch self {
        case .idle: "未启动"
        case .waiting: "等待系统音频"
        case .syncing: "正在同步"
        }
    }

    var color: Color {
        switch self {
        case .idle: .secondary
        case .waiting: .orange
        case .syncing: .green
        }
    }
}

struct MenuPanel: View {
    let model: MenuModel
    let quit: () -> Void
    @State private var showsDiagnostics = false
    @State private var settingsOpenFailed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 11)
            if let notice {
                banner(notice)
                    .padding(.bottom, 10)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if model.devices.isEmpty {
                        Text("未检测到输出设备")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 18)
                    }
                    ForEach(model.devices, id: \.uid) { device in
                        if device.uid != model.devices.first?.uid { Divider() }
                        DeviceRow(model: model, device: device)
                    }
                    if showsDiagnostics {
                        Divider()
                        diagnostics.padding(.vertical, 10)
                    }
                }
            }
            .frame(maxHeight: 380)
            Divider()
            HStack {
                DisclosureButton(title: "实时状态", expanded: showsDiagnostics) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showsDiagnostics.toggle() }
                }
                Spacer()
                Button("退出", action: quit)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.top, 10)
        }
        .padding(14)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("MacBTAudio").font(.headline)
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                Circle().fill(model.syncState.color).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(model.syncState.title).font(.caption).foregroundStyle(.secondary)
            }
            Button(model.isRunning ? "停止同步" : "开始同步") {
                if model.isRunning { model.stop() } else { model.start() }
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRunning ? Color.secondary : Color.accentColor)
            .disabled(model.isStarting || (!model.isRunning && model.selectedDevices.isEmpty))
            .keyboardShortcut(.defaultAction)
        }
    }

    private var notice: String? {
        if let message = model.message { return message }
        if let hint = model.permissionHint { return hint }
        if model.isStarting { return "正在启动。若系统请求录制权限，请在系统提示中确认。" }
        if model.syncState == .waiting {
            return (model.capture?.audibleFrames ?? 0) > 0 ? "正在等待所选设备的输出路由运行。" : "正在等待播放音频。"
        }
        return nil
    }

    private func banner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: model.message == nil ? "info.circle" : "exclamationmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if model.showsPrivacySettings {
                    Text("若此前曾升级重装，请在系统设置中点减号（-）删掉旧 MacBTAudio 条目后重启应用。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开隐私设置") { Task { await openPrivacySettings() } }
                        .controlSize(.small)
                    if settingsOpenFailed {
                        Text("请从系统设置打开「隐私与安全性 → 屏幕与系统音频录制」。")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .padding(9)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let capture = model.capture {
                Text("采集率 \(formatRate(capture.measuredSampleRate ?? capture.sampleRate)) · 非零帧 \(capture.audibleFrames)")
                ForEach(model.routes, id: \.device.uid) { route in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(route.device.name).fontWeight(.medium)
                        Text("平滑水位 \(decimal(route.filteredRingMilliseconds)) ms · 校正 \(route.correctionPPM) ppm")
                        Text("非零输出帧 \(route.outputAudibleFrames)")
                        Text("欠载 \(route.underruns) · 溢出 \(route.overflows) · 重同步 \(route.resyncs)")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("开始同步后显示采集与输出状态。")
            }
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func openPrivacySettings() async {
        for pane in ["Privacy_AudioCapture", "Privacy_ScreenCapture", "Privacy"] {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else {
                continue
            }
            if (try? await NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())) != nil {
                settingsOpenFailed = false
                return
            }
        }
        settingsOpenFailed = true
    }
}

private struct DeviceRow: View {
    let model: MenuModel
    let device: OutputDevice
    @State private var showsDelay = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var settings: DevicePreferences { model.settings(for: device.uid) }
    private var volume: Int { model.displayedVolume(uid: device.uid) }
    private var muted: Bool { model.displayedMuted(uid: device.uid) }
    private var delay: Int { settings.delay.milliseconds ?? 0 }
    private var maximumDelay: Int { DelayBaseline.maximumMilliseconds }

    private var symbol: String {
        switch device.transport {
        case "Bluetooth":
            device.name.localizedCaseInsensitiveContains("speaker") || device.name.contains("音箱")
                ? "hifispeaker" : "headphones"
        case "Built-in": "speaker.wave.2"
        case "Wired": "headphones"
        case "USB": "cable.connector"
        default: "hifispeaker"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { model.isSelected(device.uid) },
                                     set: { model.setSelected($0, uid: device.uid) })) {
                    Text(device.name)
                }
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(model.isStarting)
                Label(device.name, systemImage: symbol)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .accessibilityHidden(true)
                if device.isDefault {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.secondary)
                        .help("系统默认输出").accessibilityLabel("系统默认输出")
                }
                Spacer(minLength: 0)
                if let warning = model.hardwareWarnings[device.uid] {
                    Text(warning).font(.caption).foregroundStyle(.secondary)
                }
                DisclosureButton(title: "\(device.name) 延迟校准", expanded: showsDelay, iconOnly: true) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showsDelay.toggle() }
                }
            }
            HStack(spacing: 8) {
                Button {
                    model.setMuted(!muted, uid: device.uid)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(muted ? Color.accentColor : Color.secondary)
                .help(muted ? "取消静音" : "静音")
                .accessibilityLabel(muted ? "\(device.name) 取消静音" : "\(device.name) 静音")
                Slider(value: Binding(get: { Double(volume) },
                                      set: { model.setVolume(Int($0.rounded()), uid: device.uid) }),
                       in: 0...100) { Text("\(device.name) 音量") }
                    .labelsHidden()
                    .accessibilityValue("\(volume)%")
                Text("\(volume)%").monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 37, alignment: .trailing)
            }
            .disabled(model.isStarting)
            if showsDelay { delayControls }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.vertical, 9)
    }

    private var delayControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("微调").foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(delay) },
                                      set: { model.setDelay(.manual(Int($0.rounded())), uid: device.uid) }),
                       in: 0...Double(maximumDelay)) { Text("\(device.name) 延迟") }
                    .labelsHidden()
                    .accessibilityValue("\(delay) ms")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: adjustDelay(by: 1)
                        case .decrement: adjustDelay(by: -1)
                        @unknown default: break
                        }
                    }
                Text("\(delay) ms").monospacedDigit()
                    .frame(width: 52, alignment: .trailing)
            }
            HStack(spacing: 6) {
                Text("自动 \(model.automaticDelay(uid: device.uid)) ms · 合计 \(model.effectiveDelay(uid: device.uid)) ms")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("−1") { adjustDelay(by: -1) }
                    .disabled(delay == 0)
                    .accessibilityLabel("延迟减少 1 毫秒")
                Button("+1") { adjustDelay(by: 1) }
                    .disabled(delay == maximumDelay)
                    .accessibilityLabel("延迟增加 1 毫秒")
                Button("Auto") { model.setDelay(.automatic, uid: device.uid) }
                    .disabled(settings.delay == .automatic)
                    .help("清除手动微调，保留自动对齐")
            }
        }
        .padding(.leading, 4)
        .padding(.bottom, 2)
    }

    private func adjustDelay(by offset: Int) {
        model.setDelay(.manual(delay + offset), uid: device.uid)
    }
}

private struct DisclosureButton: View {
    let title: String
    let expanded: Bool
    var iconOnly = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 12)
                if !iconOnly { Text(title) }
            }
            .frame(minWidth: iconOnly ? 22 : nil, minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "已展开" : "已收起")
        .help(title)
    }
}

private func decimal(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...1)))
}

private func formatRate(_ value: Double) -> String {
    value > 0 ? "\(decimal(value / 1000)) kHz" : "未知"
}
