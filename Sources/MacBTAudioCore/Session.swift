import CAudioRT
import CoreAudio
import Foundation

public let capturePermissionHelp = "系统设置 → 隐私与安全性 → 屏幕与系统音频录制。授权后请退出并重新启动本命令。"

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
        guard let proc else { throw AudioFailure("CoreAudio 未返回 IOProc（设备 \(device)）") }
        try check(AudioDeviceStart(device, proc), "启动 IOProc（设备 \(device)）")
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
    private var onInvalidation: ((String) -> Void)?

    public init() {}

    public func start(devices: [OutputDevice], allowSingle: Bool = false,
                      onInvalidation: @escaping (String) -> Void) throws {
        guard !active, routes.isEmpty else { throw AudioFailure("会话已启动") }
        guard devices.count >= (allowSingle ? 1 : 2) else {
            throw AudioFailure("至少需要两台输出设备，单路排障可加 --allow-single")
        }
        guard Set(devices.map(\.id)).count == devices.count else { throw AudioFailure("输出设备不可重复") }
        guard rt_atomics_lock_free() else { throw AudioFailure("当前架构的实时原子类型不支持无锁操作") }
        self.onInvalidation = onInvalidation
        do {
            try lifecycle.start {
                let formats = try devices.map { try $0.validatedFormats() }
                let baseline = DelayBaseline.align(devices.map { $0.latency.totalMilliseconds })
                for i in devices.indices {
                    try startOutput(devices[i], baseline: baseline[i], formats: formats[i])
                }
                let process = try HAL.ownProcess()
                try startCapture(excluding: process, devices: devices)
                try registerOutputListeners(devices)
                active = true
            }
        } catch {
            clearState()
            throw error
        }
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
        routes.append(Route(device: device, formats: formats, baseline: baseline, engine: route))
    }

    private func startCapture(excluding process: AudioObjectID, devices: [OutputDevice]) throws {
        do {
            try prepareCapture(excluding: process, devices: devices)
        } catch let failure as HALError {
            let permissions: Set<OSStatus> = [kAudioDevicePermissionsError, 0x7065726D, 0x64656E79, OSStatus(EACCES), OSStatus(EPERM)]
            if permissions.contains(failure.status) {
                throw AudioFailure("系统音频录制权限被拒绝。\(capturePermissionHelp)（\(failure.localizedDescription)）")
            }
            throw AudioFailure("\(failure.localizedDescription)。若系统尚未授权录制，请检查\(capturePermissionHelp)")
        }
    }

    private func prepareCapture(excluding process: AudioObjectID, devices: [OutputDevice]) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.name = "mac-bt-audio 系统音频采集"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "创建 Process Tap")
        let tapID = tap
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
        try io.start(in: lifecycle, phase: .stopCapture)
    }

    private func registerOutputListeners(_ devices: [OutputDevice]) throws {
        let selected = Set(devices.map(\.id))
        try listen(HAL.system, HAL.address(kAudioHardwarePropertyDevices)) { session in
            guard let current = try? HAL.words(HAL.system, HAL.address(kAudioHardwarePropertyDevices)),
                  selected.isSubset(of: Set(current)) else {
                session.invalidate("所选输出设备已断开或设备列表不可用")
                return
            }
        }
        for device in devices {
            let id = device.id
            for property in [
                HAL.address(kAudioDevicePropertyDeviceIsAlive),
                HAL.address(kAudioDevicePropertyNominalSampleRate),
                HAL.address(kAudioDevicePropertyBufferFrameSize),
                HAL.address(kAudioDevicePropertyStreams, HAL.output),
                HAL.address(kAudioDevicePropertyStreamConfiguration, HAL.output),
                HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, HAL.output),
            ] {
                try listen(id, property) { session in session.invalidate("输出设备 \(id) 的状态或格式已变化") }
            }
            for stream in device.streams {
                try listen(stream, HAL.address(kAudioStreamPropertyVirtualFormat)) { session in
                    session.invalidate("输出设备 \(id) 的流格式已变化")
                }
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
        active = false
        let issues = lifecycle.close()
        clearState()
        return issues
    }

    private func clearState() {
        active = false
        routes.removeAll()
        capture = CaptureMemory()
        captureRate = 0
        captureFormats.removeAll()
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
                               resyncs: stats.resyncs, running: stats.running)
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
