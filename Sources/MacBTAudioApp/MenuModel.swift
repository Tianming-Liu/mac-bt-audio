import CoreAudio
import Foundation
import MacBTAudioCore
import Observation
import OSLog

@MainActor
protocol SessionControlling: AnyObject {
    func startInteractively(devices: [OutputDevice], allowSingle: Bool,
                            onInvalidation: @escaping (String) -> Void) async throws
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
    enum SyncState {
        case idle, waiting, syncing
    }

    private enum StartupFailure {
        case capture, other
    }

    private let log = Logger(subsystem: "com.local.mac-bt-audio.app", category: "Sync")
    private(set) var devices: [OutputDevice] = []
    private(set) var isRunning = false
    private(set) var isStarting = false
    private(set) var syncState = SyncState.idle
    private(set) var message: String?
    private(set) var permissionHint: String?
    private(set) var capture: CaptureStatus?
    private(set) var routes: [RouteStatus] = []
    private(set) var hardwareWarnings: [String: String] = [:]
    private var startupFailure: StartupFailure?

    private var preferences: Preferences
    private var runningIDs: [String: AudioDeviceID] = [:]
    private var runningBaselines: [String: Int] = [:]
    private var observation: OutputDeviceObservation?
    private var startedAt: ContinuousClock.Instant?
    @ObservationIgnored private var startup: Task<Void, Never>?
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
    var startupFailed: Bool { startupFailure != nil }
    var showsPrivacySettings: Bool { startupFailure == .capture || permissionHint != nil }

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
        guard !isRunning, !isStarting, devices.contains(where: { $0.uid == uid }) else { return }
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

    @discardableResult
    func start() -> Task<Void, Never>? {
        guard !isRunning, !isStarting else { return nil }
        message = nil
        permissionHint = nil
        startupFailure = nil
        guard refreshDevices() else { return nil }
        let outputs = selectedDevices
        guard !outputs.isEmpty else { return nil }
        isStarting = true
        syncState = .waiting
        let task = Task { [weak self] in await self?.start(outputs) ?? () }
        startup = task
        return task
    }

    func cancelStartupAndWait() async {
        stop()
        await startup?.value
    }

    private func start(_ initialOutputs: [OutputDevice]) async {
        defer {
            isStarting = false
            startup = nil
        }
        let onInvalidation: (String) -> Void = { [weak self] reason in self?.sessionInvalidated(reason) }
        var outputs = initialOutputs
        do {
            try Task.checkCancellation()
            do {
                try await session.startInteractively(devices: outputs, allowSingle: true, onInvalidation: onInvalidation)
            } catch let error as CaptureStartError where error.kind == .timedOut {
                // The system prompt can outlast the first HAL request. Retry once with a fresh session.
                try Task.checkCancellation()
                let didRefresh = refreshDevices()
                outputs = selectedDevices
                guard didRefresh, !outputs.isEmpty else {
                    clearRun()
                    return
                }
                log.notice("采集启动超时，重新建立会话一次")
                try await session.startInteractively(devices: outputs, allowSingle: true, onInvalidation: onInvalidation)
            }
            try Task.checkCancellation()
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
        } catch is CancellationError {
            stop(reportIssues: false)
        } catch {
            guard !Task.isCancelled else {
                stop(reportIssues: false)
                return
            }
            let detail = error.localizedDescription.replacingOccurrences(
                of: capturePermissionHelp,
                with: "系统设置 → 隐私与安全性 → 屏幕与系统音频录制。授权后请退出并重新打开 MacBTAudio。"
            )
            stop()
            let cleanup = message.map { "\n\($0)" } ?? ""
            message = "启动同步失败。\(detail)\(cleanup)"
            startupFailure = error is CaptureStartError ? .capture : .other
        }
    }

    func stop(reportIssues: Bool = true) {
        startup?.cancel()
        let issues = session.stop()
        clearRun()
        startupFailure = nil
        permissionHint = nil
        message = reportIssues && !issues.isEmpty ? "停止同步时遇到问题。\(issues.joined(separator: "。"))" : nil
    }

    private func sessionInvalidated(_ reason: String) {
        clearRun()
        startupFailure = nil
        permissionHint = nil
        refreshDevices()
        message = reason
    }

    private func clearRun() {
        isRunning = false
        syncState = .idle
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
        let audibleFrames = capture?.audibleFrames ?? 0
        let confirmed = audibleFrames > 0 && !routes.isEmpty &&
            routes.count == runningIDs.count && routes.allSatisfy(\.running)
        if confirmed && syncState != .syncing {
            log.notice("已采集 \(audibleFrames) 个有声帧，\(self.routes.count) 路输出正在运行")
        }
        syncState = confirmed ? .syncing : .waiting
        permissionHint = audibleFrames == 0 && startedAt.duration(to: now) >= .seconds(5)
            ? "5 秒内尚未采集到有声帧。请先播放音频。若仍无声，请检查屏幕与系统音频录制权限，授权后退出并重新打开应用。"
            : nil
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
