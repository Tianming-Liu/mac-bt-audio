import CAudioRT
import CoreAudio
import Foundation
import OSLog

public let capturePermissionHelp = "系统设置 → 隐私与安全性 → 屏幕与系统音频录制。授权后请退出并重新启动本命令。"

private let sessionLog = Logger(subsystem: "com.local.mac-bt-audio", category: "AudioSession")

public struct CaptureStartError: LocalizedError {
    public enum Kind: Sendable { case denied, timedOut, other }
    public let kind: Kind
    public let detail: String

    init(_ failure: HALError) {
        switch failure.status {
        case kAudioDevicePermissionsError, 0x7065726D, 0x64656E79, OSStatus(EACCES), OSStatus(EPERM):
            kind = .denied
        case MACH_RCV_TIMED_OUT:
            kind = .timedOut
        default:
            kind = .other
        }
        detail = failure.localizedDescription
    }

    public var errorDescription: String? {
        switch kind {
        case .denied: "系统音频录制权限被拒绝。\(capturePermissionHelp)（\(detail)）"
        case .timedOut: "等待系统音频录制启动超时。\(capturePermissionHelp)（\(detail)）"
        case .other: "\(detail)。若系统尚未授权录制，请检查\(capturePermissionHelp)"
        }
    }
}

public struct PCMBufferStatus: Sendable {
    public let count, frames, leftStride, rightStride: UInt32
    public let invalidCallbacks: UInt64

    init(_ stats: RTBufferStats) {
        count = stats.buffers
        frames = stats.frames
        leftStride = stats.left_stride
        rightStride = stats.right_stride
        invalidCallbacks = stats.invalid_callbacks
    }
}

public struct RouteStatus: Sendable {
    public let formats: [String]
    public let buffers: PCMBufferStatus
    public let device: OutputDevice
    public let baseline: DelayBaseline
    public let delayMilliseconds: Int
    public let automatic: Bool
    public let volume: Int
    public let muted: Bool
    public let driftPPM, correctionPPM: Int32
    public let ringFrames: UInt32
    public let ringMilliseconds, filteredRingMilliseconds, targetRingMilliseconds: Double
    public let underruns, overflows, resyncs: UInt64
    public let running: Bool
    public let outputCallbacks, outputFrames, outputAudibleFrames: UInt64
    public let peak: Float
    public let hardware: OutputHardwareStatus
}

public struct CaptureStatus: Sendable {
    public let formats: [String]
    public let buffers: PCMBufferStatus
    public let sampleRate: Double
    public let measuredSampleRate, callbacksPerSecond: Double?
    public let frames: UInt64
    public let audibleFrames: UInt64
}

func checkIOStop(_ status: OSStatus, device: AudioDeviceID) throws {
    switch status {
    case kAudioHardwareNotRunningError, kAudioHardwareBadDeviceError, kAudioHardwareBadObjectError:
        return
    default:
        try check(status, "停止 IOProc（设备 \(device)）")
    }
}

private final class IORegistration {
    let device: AudioDeviceID
    var proc: AudioDeviceIOProcID?

    init(device: AudioDeviceID) { self.device = device }

    func start(in lifecycle: Lifecycle, phase: Lifecycle.Phase) throws {
        try check(startOperation()(), "启动 IOProc（设备 \(device)）")
        registerStop(in: lifecycle, phase: phase)
    }

    func startOperation() throws -> @Sendable () -> OSStatus {
        guard let proc else { throw AudioFailure("CoreAudio 未返回 IOProc（设备 \(device)）") }
        let device = self.device
        return { AudioDeviceStart(device, proc) }
    }

    func registerStop(in lifecycle: Lifecycle, phase: Lifecycle.Phase) {
        guard let proc else { return }
        lifecycle.onClose(phase) {
            try checkIOStop(AudioDeviceStop(self.device, proc), device: self.device)
        }
    }

    func unregister() throws {
        guard let proc else { return }
        let result = AudioDeviceDestroyIOProcID(device, proc)
        if result != kAudioHardwareBadDeviceError && result != kAudioHardwareBadObjectError {
            try check(result, "注销 IOProc（设备 \(device)）")
        }
        self.proc = nil
    }
}

private final class CaptureMemory {
    var pointer: OpaquePointer?
}

private extension OutputDevice {
    var diagnosticName: String { "\(name)（ID \(id)，UID \(uid)）" }
}

private func reportOutputDiagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func outputDisconnection(_ device: OutputDevice, readAlive: () throws -> UInt32) throws -> String? {
    do {
        guard try readAlive() == 0 else { return nil }
        return "输出设备 \(device.diagnosticName) 已断开（DeviceIsAlive = 0）"
    } catch let failure as HALError where
        failure.status == kAudioHardwareBadDeviceError || failure.status == kAudioHardwareBadObjectError {
        return "输出设备 \(device.diagnosticName) 已断开（\(failure.localizedDescription)）"
    }
}

func outputPropertyChange<Value: Equatable>(_ name: String, previous: Value, read: () throws -> Value) throws -> String? {
    let current = try read()
    guard current != previous else { return nil }
    return "\(name)已从 \(previous) 变为 \(current)"
}

@MainActor
final class OutputDeviceListMonitor {
    private let devices: [OutputDevice]
    private let readList: () throws -> [AudioDeviceID]
    private let readAlive: (AudioDeviceID) throws -> UInt32
    private let report: (String) -> Void
    private let invalidate: (String) -> Void
    private let schedule: (@escaping @MainActor () -> Void) -> Void
    private var confirmationPending = false

    init(devices: [OutputDevice], readList: @escaping () throws -> [AudioDeviceID],
         readAlive: @escaping (AudioDeviceID) throws -> UInt32,
         report: @escaping (String) -> Void, invalidate: @escaping (String) -> Void,
         schedule: @escaping (@escaping @MainActor () -> Void) -> Void = { confirm in
             DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: confirm)
         }) {
        self.devices = devices
        self.readList = readList
        self.readAlive = readAlive
        self.report = report
        self.invalidate = invalidate
        self.schedule = schedule
    }

    func notification() {
        guard !confirmationPending else { return }
        do {
            let missing = try missingDevices()
            if !missing.isEmpty { scheduleConfirmation(missing) }
        } catch {
            report("读取输出设备列表失败，将复查。\(error.localizedDescription)")
            scheduleConfirmation([])
        }
    }

    private func missingDevices() throws -> [OutputDevice] {
        let current = Set(try readList())
        return devices.filter { !current.contains($0.id) }
    }

    private func scheduleConfirmation(_ missing: [OutputDevice]) {
        if !missing.isEmpty {
            report("输出设备列表暂缺 \(missing.map(\.diagnosticName).joined(separator: "、"))，将复查。")
        }
        let previous = Set(missing.map(\.id))
        confirmationPending = true
        schedule { [weak self] in self?.confirm(previousMissing: previous) }
    }

    private func confirm(previousMissing: Set<AudioDeviceID>) {
        confirmationPending = false
        let missing: [OutputDevice]
        do {
            missing = try missingDevices()
        } catch {
            report("复查输出设备列表失败。\(error.localizedDescription)")
            missing = []
        }
        for device in devices {
            do {
                if let reason = try outputDisconnection(device, readAlive: { try readAlive(device.id) }) {
                    invalidate(reason)
                    return
                }
            } catch {
                report("读取输出设备 \(device.diagnosticName) 的 DeviceIsAlive 失败。\(error.localizedDescription)")
            }
        }
        let confirmed = missing.filter { previousMissing.contains($0.id) }
        if !confirmed.isEmpty {
            let names = confirmed.map(\.diagnosticName).joined(separator: "、")
            invalidate("输出设备 \(names) 的 CoreAudio 输出端点已断开（复查时仍不在设备列表中）")
        } else if !missing.isEmpty {
            scheduleConfirmation(missing)
        }
    }
}

@MainActor
public final class AudioSession {
    private struct Route {
        let device: OutputDevice
        let formats: [String]
        let baseline: DelayBaseline
        let engine: OpaquePointer
        var volume = 100
        var muted = false
        var manualDelay: Int?

        var delay: Int { manualDelay ?? baseline.milliseconds }
    }

    private let lifecycle = Lifecycle()
    private var routes: [Route] = []
    private var capture = CaptureMemory()
    private var captureRate: Double = 0
    private var captureFormats: [String] = []
    private var active = false
    private var awaitingCaptureStart = false
    private var stopRequested = false
    private var outputDeviceMonitor: OutputDeviceListMonitor?
    private var onInvalidation: ((String) -> Void)?

    public init() {}

    public func start(devices: [OutputDevice], allowSingle: Bool = false,
                      onInvalidation: @escaping (String) -> Void) throws {
        try validateStart(devices, allowSingle: allowSingle)
        do {
            try lifecycle.start {
                let setup = try prepareSession(devices, onInvalidation: onInvalidation)
                try mapCaptureError { try setup.io.start(in: lifecycle, phase: .stopCapture) }
                try finishStart(devices, formats: setup.formats)
            }
        } catch {
            clearState()
            throw error
        }
    }

    /// Keep AppKit responsive while CoreAudio waits for the system consent dialog.
    public func startInteractively(devices: [OutputDevice], allowSingle: Bool = false,
                                   onInvalidation: @escaping (String) -> Void) async throws {
        try validateStart(devices, allowSingle: allowSingle)
        do {
            let setup = try prepareSession(devices, onInvalidation: onInvalidation)
            let start = try setup.io.startOperation()
            awaitingCaptureStart = true
            let status = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: start())
                }
            }
            awaitingCaptureStart = false
            setup.io.registerStop(in: lifecycle, phase: .stopCapture)
            if stopRequested { throw CancellationError() }
            try mapCaptureError { try check(status, "启动采集 IOProc（设备 \(setup.io.device)）") }
            try finishStart(devices, formats: setup.formats)
        } catch {
            let issues = stop()
            if issues.isEmpty { throw error }
            throw AudioFailure("\(error.localizedDescription)；清理异常：\(issues.joined(separator: "；"))")
        }
    }

    private func validateStart(_ devices: [OutputDevice], allowSingle: Bool) throws {
        guard !active, !awaitingCaptureStart, routes.isEmpty else { throw AudioFailure("会话已启动") }
        guard devices.count >= (allowSingle ? 1 : 2) else {
            throw AudioFailure("至少需要两台输出设备，单路排障可加 --allow-single")
        }
        guard Set(devices.map(\.id)).count == devices.count else { throw AudioFailure("输出设备不可重复") }
        guard rt_atomics_lock_free() else { throw AudioFailure("当前架构的实时原子类型不支持无锁操作") }
    }

    private func prepareSession(_ devices: [OutputDevice], onInvalidation: @escaping (String) -> Void)
        throws -> (io: IORegistration, formats: [[OutputStreamSnapshot]]) {
        self.onInvalidation = onInvalidation
        let formats = try devices.map { try $0.validatedFormats() }
        let baseline = DelayBaseline.align(devices.map { $0.latency.totalMilliseconds })
        for i in devices.indices {
            try startOutput(devices[i], baseline: baseline[i], formats: formats[i].map(\.description))
        }
        let process = try HAL.ownProcess()
        let io = try mapCaptureError { try prepareCapture(excluding: process, devices: devices) }
        return (io, formats)
    }

    private func finishStart(_ devices: [OutputDevice], formats: [[OutputStreamSnapshot]]) throws {
        for (device, original) in zip(devices, formats) {
            if let reason = try outputDisconnection(device, readAlive: {
                try HAL.read(device.id, HAL.address(kAudioDevicePropertyDeviceIsAlive), UInt32(0))
            }) { throw AudioFailure(reason) }
            guard try device.validatedFormats() == original else {
                throw AudioFailure("输出设备 \(device.diagnosticName) 的格式在启动期间已变化")
            }
        }
        try registerOutputListeners(devices, formats: formats)
        active = true
        sessionLog.notice("采集 IOProc 已启动，输出路由数：\(devices.count)")
    }

    private func startOutput(_ device: OutputDevice, baseline: DelayBaseline, formats: [String]) throws {
        guard let route = rt_route_create(device.sampleRate, UInt32(baseline.milliseconds), device.left, device.right) else {
            throw AudioFailure("分配输出缓冲区失败（设备 \(device.id)）")
        }
        let io = IORegistration(device: device.id)
        lifecycle.onClose(.releaseMemory) { [capture] in
            if io.proc == nil, capture.pointer == nil { rt_route_destroy(route) }
        }
        try check(rt_route_register(device.id, route, &io.proc), "注册输出 IOProc（设备 \(device.id)）")
        lifecycle.onClose(.unregister, io.unregister)
        try io.start(in: lifecycle, phase: .stopOutputs)
        sessionLog.notice("输出 IOProc 已启动，设备 ID：\(device.id)")
        routes.append(Route(device: device, formats: formats, baseline: baseline, engine: route))
    }

    private func mapCaptureError<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let failure as HALError {
            let error = CaptureStartError(failure)
            sessionLog.error("\(error.detail, privacy: .public)")
            throw error
        }
    }

    private func prepareCapture(excluding process: AudioObjectID, devices: [OutputDevice]) throws -> IORegistration {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.name = "mac-bt-audio 系统音频采集"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "创建 Process Tap")
        let tapID = tap
        sessionLog.notice("Process Tap 已创建，ID：\(tapID)")
        lifecycle.onClose(.destroyTap) { try check(AudioHardwareDestroyProcessTap(tapID), "销毁 Process Tap") }

        let uid = try HAL.readString(tapID, kAudioTapPropertyUID)
        let format = try HAL.read(tapID, HAL.address(kAudioTapPropertyFormat), AudioStreamBasicDescription())
        try HAL.validateFloat(format, rate: format.mSampleRate)
        guard format.mChannelsPerFrame == 2 else { throw AudioFailure("Process Tap 未提供立体声格式") }

        let composition: [String: Any] = [
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceNameKey: "mac-bt-audio 私有采集",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "创建私有 Aggregate Device")
        let aggregateID = aggregate
        sessionLog.notice("私有 Aggregate Device 已创建，ID：\(aggregateID)")
        let io = IORegistration(device: aggregateID)
        var aggregateDestroyed = false
        lifecycle.onClose(.destroyAggregate) {
            try check(AudioHardwareDestroyAggregateDevice(aggregateID), "销毁私有 Aggregate Device")
            aggregateDestroyed = true
        }

        let aggregateRate = try HAL.read(aggregateID, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0))
        let inputStreams = try HAL.words(aggregateID, HAL.address(kAudioDevicePropertyStreams, HAL.input))
        guard !inputStreams.isEmpty else { throw AudioFailure("私有 Aggregate Device 无采集流") }
        let inputFormats = try inputStreams.map { stream in
            let virtual = try HAL.read(stream, HAL.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
            try HAL.validateFloat(virtual, rate: aggregateRate)
            return virtual
        }
        guard inputFormats.reduce(UInt64(0), { $0 + UInt64($1.mChannelsPerFrame) }) == 2 else {
            throw AudioFailure("私有 Aggregate Device 未提供立体声采集流")
        }
        captureFormats = ["Process Tap \(HAL.describeFormat(format))"] +
            zip(inputStreams, inputFormats).map { "采集流 \($0) 虚拟 \(HAL.describeFormat($1))" }
        captureRate = aggregateRate
        let buffer = try HAL.read(aggregateID, HAL.address(kAudioDevicePropertyBufferFrameSize), UInt32(0))
        let captureBufferSeconds = Double(buffer) / captureRate
        let maxOutputScheduling = (devices.map { $0.latency.schedulingMilliseconds }.max() ?? 0) / 1000
        let commonLead = max(0.04, 2 * (captureBufferSeconds + maxOutputScheduling))
        for route in routes {
            // The output timestamp is the hardware handoff time. Include the route's
            // scheduling component here because the alignment baseline uses the full latency.
            let lead = commonLead + route.device.latency.schedulingMilliseconds / 1000
            guard rt_route_configure(route.engine, captureRate, lead) else {
                throw AudioFailure("配置采集缓冲区失败（设备 \(route.device.id)）")
            }
        }
        let engines = routes.map { Optional($0.engine) }
        guard let context = rt_capture_create(engines, UInt32(engines.count), captureRate) else {
            throw AudioFailure("分配采集缓冲区失败")
        }
        capture.pointer = context
        lifecycle.onClose(.releaseMemory) { [capture] in
            if io.proc == nil || aggregateDestroyed {
                rt_capture_destroy(context)
                capture.pointer = nil
            }
        }
        try check(rt_capture_register(aggregateID, context, &io.proc), "注册采集 IOProc")
        lifecycle.onClose(.unregister, io.unregister)
        try listen(tapID, HAL.address(kAudioTapPropertyFormat)) { session in
            session.invalidate("系统音频采集格式已变化")
        }
        try listen(aggregateID, HAL.address(kAudioDevicePropertyNominalSampleRate)) { session in
            session.invalidate("私有采集设备采样率已变化")
        }
        for stream in inputStreams {
            try listen(stream, HAL.address(kAudioStreamPropertyVirtualFormat)) { session in
                session.invalidate("私有采集流格式已变化")
            }
        }
        return io
    }

    private func registerOutputListeners(_ devices: [OutputDevice], formats: [[OutputStreamSnapshot]]) throws {
        let alive = HAL.address(kAudioDevicePropertyDeviceIsAlive)
        let readAlive: (AudioDeviceID) throws -> UInt32 = { try HAL.read($0, alive, UInt32(0)) }
        let deviceList = HAL.address(kAudioHardwarePropertyDevices)
        outputDeviceMonitor = OutputDeviceListMonitor(
            devices: devices, readList: { try HAL.words(HAL.system, deviceList) }, readAlive: readAlive,
            report: reportOutputDiagnostic, invalidate: { [weak self] in self?.invalidate($0) }
        )
        try listen(HAL.system, deviceList) { session in
            session.outputDeviceMonitor?.notification()
        }
        for (device, streamFormats) in zip(devices, formats) {
            let id = device.id
            try listen(id, alive) { session in
                do {
                    if let reason = try outputDisconnection(device, readAlive: { try readAlive(id) }) {
                        session.invalidate(reason)
                    }
                } catch {
                    reportOutputDiagnostic("读取输出设备 \(device.diagnosticName) 的 DeviceIsAlive 失败。\(error.localizedDescription)")
                }
            }
            let rate = HAL.address(kAudioDevicePropertyNominalSampleRate)
            try listenOutputChange(id, rate, device: device, name: "标称采样率（Hz）", previous: device.sampleRate) {
                try HAL.read(id, rate, Double(0))
            }
            let buffer = HAL.address(kAudioDevicePropertyBufferFrameSize)
            try listenOutputChange(id, buffer, device: device, name: "缓冲帧数", previous: device.latency.buffer) {
                try HAL.read(id, buffer, UInt32(0))
            }
            let streams = HAL.address(kAudioDevicePropertyStreams, HAL.output)
            try listenOutputChange(id, streams, device: device, name: "输出流列表", previous: device.streams) {
                try HAL.words(id, streams)
            }
            let configuration = HAL.address(kAudioDevicePropertyStreamConfiguration, HAL.output)
            try listenOutputChange(id, configuration, device: device, name: "各输出缓冲区声道数", previous: device.bufferChannels) {
                try HAL.bufferChannels(id, HAL.output)
            }
            let stereo = HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, HAL.output)
            try listenOutputChange(id, stereo, device: device, name: "立体声声道索引", previous: [device.left, device.right]) {
                try OutputDevice.stereoChannels(HAL.words(id, stereo), count: device.channels)
            }
            let virtual = HAL.address(kAudioStreamPropertyVirtualFormat)
            for stream in streamFormats {
                try listenOutputChange(stream.id, virtual, device: device, name: "流 \(stream.id) 的虚拟格式", previous: stream.virtual) {
                    try StreamFormat(value: HAL.read(stream.id, virtual, AudioStreamBasicDescription()))
                }
            }
        }
    }

    private func listenOutputChange<Value: Equatable>(
        _ id: AudioObjectID, _ property: AudioObjectPropertyAddress, device: OutputDevice,
        name: String, previous: Value, read: @escaping () throws -> Value
    ) throws {
        try listen(id, property) { session in
            let label = "输出设备 \(device.diagnosticName) 的\(name)"
            do {
                if let reason = try outputPropertyChange(label, previous: previous, read: read) {
                    session.invalidate(reason)
                }
            } catch {
                reportOutputDiagnostic("读取\(label)失败。\(error.localizedDescription)")
            }
        }
    }

    private func listen(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress,
                        handler: @escaping @MainActor (AudioSession) -> Void) throws {
        var property = property
        guard AudioObjectHasProperty(id, &property) else { return }
        let generation = capture
        let block: AudioObjectPropertyListenerBlock = { [weak self, weak generation] _, _ in
            MainActor.assumeIsolated {
                if let self, self.active, self.capture === generation { handler(self) }
            }
        }
        try check(AudioObjectAddPropertyListenerBlock(id, &property, .main, block), "添加设备监听器")
        let registered = property
        lifecycle.onClose(.unregister) {
            var address = registered
            let result = AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
            if result != kAudioHardwareBadDeviceError && result != kAudioHardwareBadObjectError &&
                result != kAudioHardwareBadStreamError {
                try check(result, "注销设备监听器")
            }
        }
    }

    private func invalidate(_ reason: String) {
        let report = onInvalidation
        let issues = stop()
        let cleanup = issues.isEmpty ? "" : "；清理异常：\(issues.joined(separator: "；"))"
        report?("\(reason)。会话已停止，请重新列出并选择设备。\(cleanup)")
    }

    @discardableResult
    public func stop() -> [String] {
        if awaitingCaptureStart {
            stopRequested = true
            return []
        }
        active = false
        let issues = lifecycle.close()
        clearState()
        return issues
    }

    private func clearState() {
        active = false
        stopRequested = false
        routes.removeAll()
        capture = CaptureMemory()
        captureRate = 0
        captureFormats.removeAll()
        outputDeviceMonitor = nil
        onInvalidation = nil
    }

    public func setVolume(_ value: Int, device id: AudioDeviceID) throws {
        guard (0...100).contains(value) else { throw AudioFailure("音量范围为 0–100") }
        let index = try routeIndex(id)
        routes[index].volume = value
        updateVolume(index)
    }

    public func setMuted(_ muted: Bool, device id: AudioDeviceID) throws {
        let index = try routeIndex(id)
        routes[index].muted = muted
        updateVolume(index)
    }

    private func updateVolume(_ index: Int) {
        let route = routes[index]
        rt_route_set_volume(route.engine, UInt32(route.volume), route.muted)
    }

    public func setDelay(_ milliseconds: Int?, device id: AudioDeviceID) throws {
        let maximum = DelayBaseline.maximumMilliseconds
        if let milliseconds, !(0...maximum).contains(milliseconds) {
            throw AudioFailure("延迟范围为 0–\(maximum) ms")
        }
        let index = try routeIndex(id)
        routes[index].manualDelay = milliseconds
        rt_route_set_delay(routes[index].engine, UInt32(routes[index].delay))
    }

    private func routeIndex(_ id: AudioDeviceID) throws -> Int {
        guard let index = routes.firstIndex(where: { $0.device.id == id }) else {
            throw AudioFailure("会话中没有设备 \(id)")
        }
        return index
    }

    public var statuses: [RouteStatus] {
        let capturePPM = capture.pointer.map { rt_capture_cadence($0).ppm } ?? 0
        let millisecondsPerFrame = captureRate > 0 ? 1000 / captureRate : 0
        return routes.map { route in
            let stats = rt_route_stats(route.engine)
            let relativeRate = (1 + Double(capturePPM) * 1e-6) / (1 + Double(stats.output_ppm) * 1e-6)
            let driftPPM = Int32(((relativeRate - 1) * 1e6).rounded())
            return RouteStatus(formats: route.formats, buffers: PCMBufferStatus(stats.buffers), device: route.device, baseline: route.baseline, delayMilliseconds: route.delay,
                               automatic: route.manualDelay == nil, volume: route.volume, muted: route.muted,
                               driftPPM: driftPPM, correctionPPM: stats.correction_ppm, ringFrames: stats.level,
                               ringMilliseconds: Double(stats.level) * millisecondsPerFrame,
                               filteredRingMilliseconds: Double(stats.filtered_frames) * millisecondsPerFrame,
                               targetRingMilliseconds: Double(stats.target_frames) * millisecondsPerFrame,
                               underruns: stats.underruns, overflows: stats.overflows,
                               resyncs: stats.resyncs, running: stats.running,
                               outputCallbacks: stats.output_callbacks, outputFrames: stats.output_frames,
                               outputAudibleFrames: stats.output_audible_frames, peak: stats.peak,
                               hardware: route.device.hardwareStatus())
        }
    }

    public var captureStatus: CaptureStatus? {
        guard let capture = capture.pointer else { return nil }
        let cadence = rt_capture_cadence(capture)
        return CaptureStatus(formats: captureFormats, buffers: PCMBufferStatus(rt_capture_buffers(capture)),
                             sampleRate: captureRate,
                             measuredSampleRate: cadence.callbacks_millihz > 0 ? captureRate * (1 + Double(cadence.ppm) * 1e-6) : nil,
                             callbacksPerSecond: cadence.callbacks_millihz > 0 ? Double(cadence.callbacks_millihz) / 1000 : nil,
                             frames: rt_capture_frames(capture),
                             audibleFrames: rt_capture_audible_frames(capture))
    }
}
