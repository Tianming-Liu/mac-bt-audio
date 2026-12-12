import CoreAudio
import Foundation
import MacBTAudioCore
import Observation

@MainActor
protocol SessionControlling: AnyObject {
    func start(devices: [OutputDevice], allowSingle: Bool, onInvalidation: @escaping (String) -> Void) throws
    func stop() -> [String]
    func setVolume(_ value: Int, device id: AudioDeviceID) throws
    func setMuted(_ muted: Bool, device id: AudioDeviceID) throws
    func setDelay(_ milliseconds: Int?, device id: AudioDeviceID) throws
    var captureStatus: CaptureStatus? { get }
    var statuses: [RouteStatus] { get }
}

extension AudioSession: SessionControlling {}

@MainActor @Observable
final class MenuModel {
    private(set) var devices: [OutputDevice] = []
    private(set) var isRunning = false
    private(set) var message: String?
    private(set) var permissionHint: String?
    private(set) var capture: CaptureStatus?
    private(set) var routes: [RouteStatus] = []
    private(set) var hardwareWarnings: [String: String] = [:]

    private var preferences: Preferences
    private var runningIDs: [String: AudioDeviceID] = [:]
    private var runningBaselines: [String: Int] = [:]
    private var observation: OutputDeviceObservation?
    private var startedAt: ContinuousClock.Instant?
    private let store: PreferencesStore
    private let session: any SessionControlling
    private let enumerate: () throws -> [OutputDevice]
    private let hardwareStatus: (OutputDevice) -> OutputHardwareStatus

    init(store: PreferencesStore = PreferencesStore(), session: any SessionControlling = AudioSession(),
         enumerate: @escaping () throws -> [OutputDevice] = OutputDevice.enumerate,
         hardwareStatus: @escaping (OutputDevice) -> OutputHardwareStatus = { $0.hardwareStatus() }) {
        self.store = store
        self.session = session
        self.enumerate = enumerate
        self.hardwareStatus = hardwareStatus
        self.preferences = store.load()
    }

    var selectedDevices: [OutputDevice] { devices.filter { isSelected($0.uid) } }

    func observeDevices() {
        guard observation == nil else { return }
        do {
            observation = try OutputDeviceObservation { [weak self] in self?.refreshDevices() }
        } catch {
            message = error.localizedDescription
        }
        refreshDevices()
    }

    func stopObservingDevices() {
        observation?.invalidate()
        observation = nil
    }

    func shutdown() {
        stopObservingDevices()
        stop()
    }

    @discardableResult
    func refreshDevices() -> Bool {
        do {
            var seen: Set<String> = []
            devices = try enumerate().filter { !$0.uid.isEmpty && seen.insert($0.uid).inserted }
            refreshHardwareWarnings()
            return true
        } catch {
            message = "读取输出设备失败。\(error.localizedDescription)"
            return false
        }
    }

    func settings(for uid: String) -> DevicePreferences {
        preferences.devices[uid] ?? DevicePreferences()
    }

    func isSelected(_ uid: String) -> Bool { preferences.selectedUIDs.contains(uid) }

    func setSelected(_ selected: Bool, uid: String) {
        guard !isRunning, devices.contains(where: { $0.uid == uid }) else { return }
        if selected {
            preferences.selectedUIDs.insert(uid)
        } else {
            preferences.selectedUIDs.remove(uid)
        }
        store.save(preferences)
        refreshHardwareWarnings()
    }

    func effectiveDelay(uid: String) -> Int {
        if let manual = settings(for: uid).delay.milliseconds { return manual }
        if isRunning { return runningBaselines[uid] ?? 0 }
        return Self.baselines(for: selectedDevices)[uid] ?? 0
    }

    private static func baselines(for devices: [OutputDevice]) -> [String: Int] {
        let delays = DelayBaseline.align(devices.map { $0.latency.totalMilliseconds })
        return Dictionary(uniqueKeysWithValues: zip(devices.map(\.uid), delays.map(\.milliseconds)))
    }

    func setVolume(_ volume: Int, uid: String) {
        let previous = settings(for: uid)
        let value = DevicePreferences(volume: volume, muted: previous.muted, delay: previous.delay)
        update(value, uid: uid) { try session.setVolume(value.volume, device: $0) }
    }

    func setMuted(_ muted: Bool, uid: String) {
        let previous = settings(for: uid)
        let value = DevicePreferences(volume: previous.volume, muted: muted, delay: previous.delay)
        update(value, uid: uid) { try session.setMuted(muted, device: $0) }
    }

    func setDelay(_ delay: DelayMode, uid: String) {
        let previous = settings(for: uid)
        let value = DevicePreferences(volume: previous.volume, muted: previous.muted, delay: delay)
        update(value, uid: uid) { try session.setDelay(value.delay.milliseconds, device: $0) }
    }

    private func update(_ value: DevicePreferences, uid: String, apply: (AudioDeviceID) throws -> Void) {
        do {
            if let id = runningIDs[uid] { try apply(id) }
            preferences.devices[uid] = value
            store.save(preferences)
        } catch {
            message = error.localizedDescription
        }
    }

    func start() {
        guard !isRunning else { return }
        message = nil
        permissionHint = nil
        guard refreshDevices() else { return }
        let outputs = selectedDevices
        guard !outputs.isEmpty else { return }
        do {
            try session.start(devices: outputs, allowSingle: true) { [weak self] reason in
                self?.sessionInvalidated(reason)
            }
            for device in outputs {
                let value = settings(for: device.uid)
                try session.setVolume(value.volume, device: device.id)
                try session.setMuted(value.muted, device: device.id)
                try session.setDelay(value.delay.milliseconds, device: device.id)
            }
            runningIDs = Dictionary(uniqueKeysWithValues: outputs.map { ($0.uid, $0.id) })
            runningBaselines = Self.baselines(for: outputs)
            startedAt = .now
            isRunning = true
            sampleStatus()
        } catch {
            let detail = error.localizedDescription.replacingOccurrences(
                of: capturePermissionHelp,
                with: "系统设置 → 隐私与安全性 → 屏幕与系统音频录制。授权后请退出并重新打开 MacBTAudio。"
            )
            stop()
            let cleanup = message.map { "\n\($0)" } ?? ""
            message = "启动同步失败。\(detail)\(cleanup)"
            if detail.contains("系统音频录制权限被拒绝") || detail.contains("系统尚未授权录制") {
                permissionHint = "请在「隐私与安全性 → 屏幕与系统音频录制」中允许 MacBTAudio，然后退出并重新打开应用。"
            }
        }
    }

    func stop() {
        let issues = session.stop()
        clearRun()
        permissionHint = nil
        message = issues.isEmpty ? nil : "停止同步时遇到问题。\(issues.joined(separator: "。"))"
    }

    private func sessionInvalidated(_ reason: String) {
        clearRun()
        permissionHint = nil
        refreshDevices()
        message = reason
    }

    private func clearRun() {
        isRunning = false
        startedAt = nil
        runningIDs = [:]
        runningBaselines = [:]
        capture = nil
        routes = []
    }

    func sampleStatus(now: ContinuousClock.Instant = .now) {
        guard let startedAt else { return }
        capture = session.captureStatus
        routes = session.statuses
        if let capture, startedAt.duration(to: now) >= .seconds(5) {
            permissionHint = capture.audibleFrames == 0
                ? "已运行至少 5 秒，尚未采集到有声帧。请播放一段音频。若仍无声，请检查系统音频录制权限，授权后重新打开应用。"
                : nil
        }
    }

    func refreshHardwareWarnings() {
        var warnings: [String: String] = [:]
        for device in selectedDevices {
            let hardware = hardwareStatus(device)
            if hardware.muted == true {
                warnings[device.uid] = "系统已静音"
            } else if let volume = hardware.virtualMainVolume ?? hardware.mainVolumeScalar, volume < 0.05 {
                warnings[device.uid] = "系统音量低于 5%"
            }
        }
        hardwareWarnings = warnings
    }
}
