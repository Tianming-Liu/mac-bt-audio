import AudioToolbox
import CAudioRT
import CoreAudio
import Foundation

struct HALError: LocalizedError {
    let operation: String
    let status: OSStatus

    var errorDescription: String? {
        let code = UInt32(bitPattern: status)
        let bytes = (0..<4).reversed().map { UInt8(truncatingIfNeeded: code >> ($0 * 8)) }
        let printable = bytes.allSatisfy { (32...126).contains($0) }
        let detail = printable ? "\(status) ('\(String(decoding: bytes, as: UTF8.self))')" : "\(status)"
        return "\(operation)失败，OSStatus \(detail)"
    }
}

struct AudioFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw HALError(operation: operation, status: status) }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let output = AudioObjectPropertyScope(kAudioDevicePropertyScopeOutput)
    static let input = AudioObjectPropertyScope(kAudioDevicePropertyScopeInput)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func read<T>(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ initial: T) throws -> T {
        var property = property
        var value = initial
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        try withUnsafeMutableBytes(of: &value) { bytes in
            try check(AudioObjectGetPropertyData(id, &property, 0, nil, &size, bytes.baseAddress!),
                      "读取属性 \(property.mSelector)（对象 \(id)）")
        }
        guard size == expected else { throw AudioFailure("CoreAudio 属性大小异常（对象 \(id)）") }
        return value
    }

    static func isSettable(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(id, &property, &settable) == noErr && settable.boolValue
    }

    static func write<T>(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ value: T) -> Bool {
        guard isSettable(id, property) else { return false }
        var property = property
        return withUnsafeBytes(of: value) { bytes in
            AudioObjectSetPropertyData(id, &property, 0, nil, UInt32(bytes.count), bytes.baseAddress!) == noErr
        }
    }

    static func readString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        let value = try read(id, address(selector), Optional<Unmanaged<CFString>>.none)
        guard let value else { throw AudioFailure("CoreAudio 字符串为空（对象 \(id)）") }
        return value.takeRetainedValue() as String
    }

    static func words(
        _ id: AudioObjectID, _ property: AudioObjectPropertyAddress,
        readSize: (AudioObjectID, inout AudioObjectPropertyAddress, inout UInt32) -> OSStatus = {
            AudioObjectGetPropertyDataSize($0, &$1, 0, nil, &$2)
        },
        readData: (AudioObjectID, inout AudioObjectPropertyAddress, inout UInt32, UnsafeMutableRawPointer) -> OSStatus = {
            AudioObjectGetPropertyData($0, &$1, 0, nil, &$2, $3)
        }
    ) throws -> [UInt32] {
        var property = property
        func readWords() throws -> [UInt32] {
            var size: UInt32 = 0
            try check(readSize(id, &property, &size), "读取属性大小（对象 \(id)）")
            let wordSize = UInt32(MemoryLayout<UInt32>.stride)
            guard size % wordSize == 0 else { throw AudioFailure("CoreAudio 列表大小异常（对象 \(id)）") }
            guard size > 0 else { return [] }
            let capacity = size
            var values = [UInt32](repeating: 0, count: Int(capacity / wordSize))
            try values.withUnsafeMutableBytes { bytes in
                try check(readData(id, &property, &size, bytes.baseAddress!), "读取 CoreAudio 列表（对象 \(id)）")
            }
            guard size <= capacity, size % wordSize == 0 else {
                throw AudioFailure("CoreAudio 列表大小异常（对象 \(id)）")
            }
            return Array(values.prefix(Int(size / wordSize)))
        }
        for _ in 0..<2 {
            do { return try readWords() }
            catch let failure as HALError where failure.status == kAudioHardwareBadPropertySizeError {
                // CoreAudio may change the list size between the two calls.
            }
        }
        return try readWords()
    }

    static func bufferChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) throws -> [UInt32] {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size), "读取声道配置大小")
        guard size >= MemoryLayout<UInt32>.size else { return [] }
        let capacity = Int(size)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(AudioObjectGetPropertyData(id, &property, 0, nil, &size, storage), "读取声道配置")
        guard size >= MemoryLayout<UInt32>.size, size <= capacity else {
            throw AudioFailure("CoreAudio 声道配置大小异常（对象 \(id)）")
        }
        let count = Int(storage.load(as: UInt32.self))
        guard count > 0 else { return [] }
        let headerSize = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
        guard headerSize + count * MemoryLayout<AudioBuffer>.stride <= size else {
            throw AudioFailure("CoreAudio 声道配置大小异常（对象 \(id)）")
        }
        return UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
            .map(\.mNumberChannels)
    }

    static func ownProcess(
        lookup: (pid_t) throws -> AudioObjectID = processObject,
        wait: () -> Void = { Thread.sleep(forTimeInterval: 0.015) }
    ) throws -> AudioObjectID {
        let pid = getpid()
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(300)
        repeat {
            let process = try lookup(pid)
            if process != kAudioObjectUnknown { return process }
            if clock.now < deadline { wait() }
        } while clock.now < deadline
        throw AudioFailure("等待 300 毫秒后，CoreAudio 仍未识别输出进程（PID \(pid)）")
    }

    private static func processObject(_ pid: pid_t) throws -> AudioObjectID {
        var pid = pid
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        try check(AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<pid_t>.size),
                                             &pid, &size, &process), "查找本进程的 CoreAudio 对象")
        return process
    }

    static func validateFloat(_ format: AudioStreamBasicDescription, rate: Double) throws {
        let flags = format.mFormatFlags
        let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
        let stride = planar ? 4 : 4 * UInt64(format.mChannelsPerFrame)
        guard format.mFormatID == kAudioFormatLinearPCM,
              flags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked) == (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked),
              flags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger) == 0,
              format.mBitsPerChannel == 32, format.mFramesPerPacket == 1,
              format.mChannelsPerFrame > 0, UInt64(format.mBytesPerFrame) == stride,
              format.mBytesPerPacket == format.mBytesPerFrame,
              format.mSampleRate == rate else {
            throw AudioFailure("实时引擎需要与标称采样率一致的原生 Float32 PCM（当前格式 \(describeFormat(format))）")
        }
    }

    static func describeFormat(_ format: AudioStreamBasicDescription) -> String {
        let flags = format.mFormatFlags
        let sampleType: String
        switch (format.mFormatID, flags & kAudioFormatFlagIsFloat != 0, flags & kAudioFormatFlagIsSignedInteger != 0) {
        case (kAudioFormatLinearPCM, true, _): sampleType = "Float"
        case (kAudioFormatLinearPCM, false, true): sampleType = "Int"
        case (kAudioFormatLinearPCM, false, false): sampleType = "UInt"
        default: sampleType = "format 0x" + String(format.mFormatID, radix: 16) + " / "
        }
        let layout = flags & kAudioFormatFlagIsNonInterleaved != 0 ? "planar" : "interleaved"
        let rate = String(format: "%.0f", format.mSampleRate)
        return "\(rate) Hz \(sampleType)\(format.mBitsPerChannel) \(format.mChannelsPerFrame)ch \(layout) \(format.mBytesPerFrame) B/frame flags=0x\(String(flags, radix: 16))"
    }
}

public struct DeviceLatency: Sendable {
    public let device, stream, safety, buffer: UInt32
    public let sampleRate: Double

    public func milliseconds(_ frames: UInt32) -> Double {
        sampleRate > 0 ? Double(frames) * 1000 / sampleRate : 0
    }

    public var totalMilliseconds: Double {
        [device, stream, safety, buffer].reduce(0) { $0 + milliseconds($1) }
    }

    var schedulingMilliseconds: Double { milliseconds(safety) + milliseconds(buffer) }
}

public struct OutputDevice: Sendable {
    public let id: AudioDeviceID
    public let name, uid, transport: String
    public let isDefault: Bool
    public var channels: Int { bufferChannels.reduce(0) { $0 + Int($1) } }
    let bufferChannels: [UInt32]
    public let latency: DeviceLatency
    public var sampleRate: Double { latency.sampleRate }
    let streams: [AudioStreamID]
    let left, right: UInt32

    static func stereoChannels(_ preferred: [UInt32], count: Int) -> [UInt32] {
        guard preferred.count == 2, preferred[0] != preferred[1],
              preferred.allSatisfy({ $0 >= 1 && $0 <= count }) else {
            return [0, count > 1 ? 1 : 0]
        }
        return preferred.map { $0 - 1 }
    }

    public static func enumerate() throws -> [Self] {
        let defaultID = try? HAL.read(HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), AudioDeviceID(0))
        let ids = try HAL.words(HAL.system, HAL.address(kAudioHardwarePropertyDevices))
        return ids.sorted().compactMap { id in
            guard let bufferChannels = try? HAL.bufferChannels(id, HAL.output) else { return nil }
            let channels = bufferChannels.reduce(0) { $0 + Int($1) }
            guard channels > 0 else { return nil }

            let rate = (try? HAL.read(id, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0))) ?? 0
            let streams = (try? HAL.words(id, HAL.address(kAudioDevicePropertyStreams, HAL.output))) ?? []
            let preferred = (try? HAL.words(id, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, HAL.output))) ?? []
            let stereo = stereoChannels(preferred, count: channels)
            let (left, right) = (stereo[0], stereo[1])

            let streamLatency = streams.compactMap { stream -> UInt32? in
                guard let first = try? HAL.read(stream, HAL.address(kAudioStreamPropertyStartingChannel), UInt32(1)),
                      let format = try? HAL.read(stream, HAL.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
                else { return nil }
                let end = UInt64(first) + UInt64(format.mChannelsPerFrame)
                guard [left, right].contains(where: { UInt64($0) + 1 >= first && UInt64($0) + 1 < end }) else { return nil }
                return try? HAL.read(stream, HAL.address(kAudioStreamPropertyLatency), UInt32(0))
            }.max() ?? 0
            let latency = DeviceLatency(
                device: (try? HAL.read(id, HAL.address(kAudioDevicePropertyLatency, HAL.output), UInt32(0))) ?? 0,
                stream: streamLatency,
                safety: (try? HAL.read(id, HAL.address(kAudioDevicePropertySafetyOffset, HAL.output), UInt32(0))) ?? 0,
                buffer: (try? HAL.read(id, HAL.address(kAudioDevicePropertyBufferFrameSize), UInt32(0))) ?? 0,
                sampleRate: rate
            )
            let type = (try? HAL.read(id, HAL.address(kAudioDevicePropertyTransportType), UInt32(0))) ?? 0
            let wiredJack = type == kAudioDeviceTransportTypeBuiltIn &&
                (try? HAL.read(id, HAL.address(kAudioDevicePropertyJackIsConnected, HAL.output), UInt32(0))) == 1
            return OutputDevice(id: id,
                                name: (try? HAL.readString(id, kAudioObjectPropertyName)) ?? "设备 \(id)",
                                uid: (try? HAL.readString(id, kAudioDevicePropertyDeviceUID)) ?? "",
                                transport: wiredJack ? "Wired" : transportName(type),
                                isDefault: id == defaultID, bufferChannels: bufferChannels,
                                latency: latency, streams: streams, left: left, right: right)
        }
    }

    private static func transportName(_ type: UInt32) -> String {
        switch type {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
        case kAudioDeviceTransportTypeBuiltIn: "Built-in"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeVirtual: "Virtual"
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: "Aggregate"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeHDMI: "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
        case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        case kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire: "Wired"
        case kAudioDeviceTransportTypeAVB: "AVB"
        default: "Unknown"
        }
    }

    func validatedFormats() throws -> [OutputStreamSnapshot] {
        guard (1000...768000).contains(sampleRate), !streams.isEmpty else {
            throw AudioFailure("设备 \(id) 的输出格式或采样率不可用")
        }
        return try streams.map { stream in
            let format = try HAL.read(stream, HAL.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
            do { try HAL.validateFloat(format, rate: sampleRate) }
            catch { throw AudioFailure("设备 \(id)（\(name)）\(error.localizedDescription)") }
            let physical = try? HAL.read(stream, HAL.address(kAudioStreamPropertyPhysicalFormat), AudioStreamBasicDescription())
            let physicalDescription = physical.map { "，物理 \(HAL.describeFormat($0))" } ?? ""
            return OutputStreamSnapshot(id: stream, virtual: StreamFormat(value: format),
                                        description: "流 \(stream) 虚拟 \(HAL.describeFormat(format))\(physicalDescription)")
        }
    }

    private static let hardwareVolumeProperty = HAL.address(
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, HAL.output)
    private static let hardwareMuteProperty = HAL.address(kAudioDevicePropertyMute, HAL.output)

    @discardableResult
    public func setHardwareVolume(_ percent: Int) -> Bool {
        HAL.write(id, Self.hardwareVolumeProperty, Float32(min(100, max(0, percent))) / 100)
    }

    @discardableResult
    public func setHardwareMuted(_ muted: Bool) -> Bool {
        HAL.write(id, Self.hardwareMuteProperty, UInt32(muted ? 1 : 0))
    }

    public func hardwareStatus() -> OutputHardwareStatus {
        let mute = try? HAL.read(id, Self.hardwareMuteProperty, UInt32(0))
        let virtualVolume = try? HAL.read(id, Self.hardwareVolumeProperty, Float32(0))
        let volume = try? HAL.read(id, HAL.address(kAudioDevicePropertyVolumeScalar, HAL.output), Float32(0))
        let running = try? HAL.read(id, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere), UInt32(0))
        let active = streams.map { stream in
            let value = try? HAL.read(stream, HAL.address(kAudioStreamPropertyIsActive), UInt32(0))
            return OutputHardwareStatus.Stream(id: stream, active: value.map { $0 != 0 })
        }
        return OutputHardwareStatus(muted: mute.map { $0 != 0 }, virtualMainVolume: virtualVolume,
                                    mainVolumeScalar: volume, runningSomewhere: running.map { $0 != 0 },
                                    streams: active,
                                    canSetVolume: HAL.isSettable(id, Self.hardwareVolumeProperty),
                                    canSetMute: HAL.isSettable(id, Self.hardwareMuteProperty))
    }
}

public struct OutputHardwareStatus: Sendable {
    public struct Stream: Sendable {
        public let id: AudioStreamID
        public let active: Bool?
    }

    public let muted: Bool?
    public let virtualMainVolume, mainVolumeScalar: Float?
    public let runningSomewhere: Bool?
    public let streams: [Stream]
    public let canSetVolume, canSetMute: Bool

    public var volumePercent: Int? {
        guard let virtualMainVolume, virtualMainVolume.isFinite else { return nil }
        return Int((min(1, max(0, virtualMainVolume)) * 100).rounded())
    }

    init(muted: Bool?, virtualMainVolume: Float?, mainVolumeScalar: Float?, runningSomewhere: Bool?,
         streams: [Stream], canSetVolume: Bool = false, canSetMute: Bool = false) {
        self.muted = muted
        self.virtualMainVolume = virtualMainVolume
        self.mainVolumeScalar = mainVolumeScalar
        self.runningSomewhere = runningSomewhere
        self.streams = streams
        self.canSetVolume = canSetVolume
        self.canSetMute = canSetMute
    }
}

struct OutputStreamSnapshot: Equatable {
    let id: AudioStreamID
    let virtual: StreamFormat
    let description: String
}

struct StreamFormat: Equatable, CustomStringConvertible {
    let value: AudioStreamBasicDescription

    static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.value
        let b = rhs.value
        return a.mSampleRate == b.mSampleRate && a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags &&
            a.mBytesPerPacket == b.mBytesPerPacket && a.mFramesPerPacket == b.mFramesPerPacket &&
            a.mBytesPerFrame == b.mBytesPerFrame && a.mChannelsPerFrame == b.mChannelsPerFrame &&
            a.mBitsPerChannel == b.mBitsPerChannel
    }

    var description: String {
        "\(value.mSampleRate) Hz format=0x\(String(value.mFormatID, radix: 16)) " +
            "flags=0x\(String(value.mFormatFlags, radix: 16)) \(value.mChannelsPerFrame)ch \(value.mBitsPerChannel)bit " +
            "\(value.mBytesPerFrame) B/frame \(value.mBytesPerPacket) B/packet \(value.mFramesPerPacket) frames/packet"
    }
}

public struct DelayBaseline: Equatable, Sendable {
    public static let maximumMilliseconds = Int(RT_DELAY_MAX_MS)
    public let milliseconds: Int
    public let clipped: Bool

    /// Manual calibration is additional to the automatic compensation, including at 500 ms.
    public func addingManual(_ milliseconds: Int?) -> Int {
        self.milliseconds + min(Self.maximumMilliseconds, max(0, milliseconds ?? 0))
    }

    public static func align(_ reportedMilliseconds: [Double]) -> [Self] {
        let latencies = reportedMilliseconds.map { $0.isFinite ? max(0, $0) : 0 }
        let maximum = latencies.max() ?? 0
        return latencies.map { latency in
            let difference = maximum - latency
            let maximumDelay = Double(maximumMilliseconds)
            return Self(milliseconds: Int(min(maximumDelay, difference).rounded()), clipped: difference > maximumDelay)
        }
    }
}
