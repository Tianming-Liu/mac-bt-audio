import AppKit
import MacBTAudioCore
import SwiftUI

struct MenuPanel: View {
    let model: MenuModel
    let quit: () -> Void
    let showsObstructionHint: Bool
    @State private var showsDiagnostics = false
    @State private var settingsOpenFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.devices.isEmpty {
                        Text("未检测到输出设备").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 90)
                    }
                    ForEach(model.devices, id: \.uid) { device in
                        DeviceCard(model: model, device: device)
                    }
                    DisclosureGroup("实时状态", isExpanded: $showsDiagnostics) {
                        diagnostics.padding(.top, 6)
                    }
                }
                .padding(14)
            }
            .frame(maxHeight: 420)
            Divider()
            HStack {
                Button("退出", action: quit)
                Spacer()
                if model.isRunning {
                    Button("停止同步", action: model.stop).keyboardShortcut(.defaultAction)
                } else {
                    Button("开始同步", action: model.start).keyboardShortcut(.defaultAction)
                        .disabled(model.selectedDevices.isEmpty)
                }
            }
            .padding(14)
        }
        .frame(width: 410)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("MacBTAudio").font(.headline)
                Spacer()
                Label(model.isRunning ? "同步中" : "已停止",
                      systemImage: model.isRunning ? "waveform" : "circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if showsObstructionHint {
                banner {
                    Text("菜单栏图标可能被刘海或状态栏空间遮挡，已自动弹出控制窗口。可随时再次打开 MacBTAudio 呼出。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            switch model.selectedDevices.count {
            case 0: Text("请选择输出设备").foregroundStyle(.secondary)
            case 1: Text("当前仅选 1 台设备").foregroundStyle(.secondary)
            default: Text("已选 \(model.selectedDevices.count) 台设备").foregroundStyle(.secondary)
            }
            if let message = model.message {
                banner {
                    Label(message, systemImage: "exclamationmark.circle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let hint = model.permissionHint {
                banner {
                    Text(hint).fixedSize(horizontal: false, vertical: true)
                    Button("打开隐私设置") {
                        Task { await openPrivacySettings() }
                    }
                    if settingsOpenFailed {
                        Text("请从苹果菜单打开系统设置，再进入「隐私与安全性」。")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout)
    }

    private func banner<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let capture = model.capture {
                Text("采集 \(sampleRate(capture.sampleRate)) · 非零帧 \(capture.audibleFrames)")
                ForEach(model.routes, id: \.device.uid) { route in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(route.device.name).fontWeight(.medium)
                        Text("平滑水位 \(decimal(route.filteredRingMilliseconds)) ms · 校正 \(route.correctionPPM) ppm")
                        Text("欠载 \(route.underruns) · 溢出 \(route.overflows) · 重同步 \(route.resyncs)")
                        Text("非零输出帧 \(route.outputAudibleFrames)")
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

private struct DeviceCard: View {
    let model: MenuModel
    let device: OutputDevice

    private var settings: DevicePreferences { model.settings(for: device.uid) }
    private var delay: Int { model.effectiveDelay(uid: device.uid) }
    private var maximumDelay: Int { DelayBaseline.maximumMilliseconds }

    private var symbol: String {
        switch device.transport {
        case "Bluetooth": device.name.localizedCaseInsensitiveContains("speaker") ||
            device.name.contains("音箱") ? "hifispeaker" : "headphones"
        case "Built-in": "speaker.wave.2"
        case "USB": "cable.connector"
        case "Wired": "headphones"
        default: "hifispeaker"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Toggle(isOn: Binding(get: { model.isSelected(device.uid) },
                                     set: { model.setSelected($0, uid: device.uid) })) {
                    Label(device.name, systemImage: symbol).font(.headline)
                }
                .toggleStyle(.checkbox)
                .disabled(model.isRunning)
                Spacer(minLength: 4)
                if device.isDefault { Text("默认输出").font(.caption).foregroundStyle(.secondary) }
            }
            Text("\(sampleRate(device.sampleRate)) · 上报延迟 \(decimal(device.latency.totalMilliseconds)) ms")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let warning = model.hardwareWarnings[device.uid] {
                Label(warning, systemImage: "speaker.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }
            Divider()
            HStack {
                Slider(value: Binding(get: { Double(settings.volume) },
                                      set: { value in model.setVolume(Int(value.rounded()), uid: device.uid) }),
                       in: 0...100, step: 1) {
                    Text("音量")
                }
                Text("\(settings.volume)%").monospacedDigit()
                    .frame(width: 42, alignment: .trailing)
                Toggle(isOn: Binding(get: { settings.muted }, set: { model.setMuted($0, uid: device.uid) })) {
                    Image(systemName: settings.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .accessibilityLabel(settings.muted ? "取消静音" : "静音")
                }
                .toggleStyle(.button)
                .help(settings.muted ? "取消静音" : "静音")
                .accessibilityLabel("独立静音")
            }
            HStack {
                Slider(value: Binding(get: { Double(delay) },
                                      set: { value in model.setDelay(.manual(Int(value.rounded())), uid: device.uid) }),
                       in: 0...Double(maximumDelay), step: 1) {
                    Text("延迟")
                }
                Text("\(delay) ms").monospacedDigit().frame(width: 54, alignment: .trailing)
            }
            HStack(spacing: 6) {
                Text(settings.delay == .automatic ? "自动" : "手动")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("−1 ms") { model.setDelay(.manual(delay - 1), uid: device.uid) }
                    .disabled(delay == 0)
                Button("+1 ms") { model.setDelay(.manual(delay + 1), uid: device.uid) }
                    .disabled(delay == maximumDelay)
                Button("Auto") { model.setDelay(.automatic, uid: device.uid) }
                    .disabled(settings.delay == .automatic)
                    .help("恢复自动延迟")
                    .accessibilityLabel("恢复自动延迟")
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

private func decimal(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...1)))
}

private func sampleRate(_ value: Double) -> String {
    value > 0 ? "\(decimal(value / 1000)) kHz" : "采样率未知"
}
