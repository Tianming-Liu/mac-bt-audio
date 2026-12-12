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

    static func readString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        let value = try read(id, address(selector), Optional<Unmanaged<CFString>>.none)
        guard let value else { throw AudioFailure("CoreAudio 字符串为空（对象 \(id)）") }
        return value.takeRetainedValue() as String
    }

    static func words(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress) throws -> [UInt32] {
        var property = property
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size), "读取属性大小（对象 \(id)）")
        let wordSize = UInt32(MemoryLayout<UInt32>.stride)
        guard size % wordSize == 0 else { throw AudioFailure("CoreAudio 列表大小异常（对象 \(id)）") }
        guard size > 0 else { return [] }
        var values = [UInt32](repeating: 0, count: Int(size / wordSize))
        try values.withUnsafeMutableBytes { bytes in
            try check(AudioObjectGetPropertyData(id, &property, 0, nil, &size, bytes.baseAddress!),
                      "读取 CoreAudio 列表（对象 \(id)）")
        }
        return Array(values.prefix(Int(size / wordSize)))
    }

    static func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) throws -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size), "读取声道配置大小")
        guard size >= MemoryLayout<UInt32>.size else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(AudioObjectGetPropertyData(id, &property, 0, nil, &size, storage), "读取声道配置")
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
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
    public let channels: Int
    public let latency: DeviceLatency
    public var sampleRate: Double { latency.sampleRate }
    let streams: [AudioStreamID]
    let left, right: UInt32

    public static func enumerate() throws -> [Self] {
        let defaultID = try? HAL.read(HAL.system, HAL.address(kAudioHardwarePropertyDefaultOutputDevice), AudioDeviceID(0))
        let ids = try HAL.words(HAL.system, HAL.address(kAudioHardwarePropertyDevices))
        return ids.sorted().compactMap { id in
            guard let channels = try? HAL.channels(id, HAL.output), channels > 0 else { return nil }

            let rate = (try? HAL.read(id, HAL.address(kAudioDevicePropertyNominalSampleRate), Double(0))) ?? 0
            let streams = (try? HAL.words(id, HAL.address(kAudioDevicePropertyStreams, HAL.output))) ?? []
            let preferred = (try? HAL.words(id, HAL.address(kAudioDevicePropertyPreferredChannelsForStereo, HAL.output))) ?? []
            let validPair = preferred.count == 2 && preferred[0] != preferred[1] &&
                preferred.allSatisfy { $0 >= 1 && $0 <= channels }
            let left = validPair ? preferred[0] - 1 : 0
            let right = validPair ? preferred[1] - 1 : (channels > 1 ? 1 : 0)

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
                                isDefault: id == defaultID, channels: channels,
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

    func validatedFormats() throws -> [String] {
        guard (1000...768000).contains(sampleRate), !streams.isEmpty else {
            throw AudioFailure("设备 \(id) 的输出格式或采样率不可用")
        }
        return try streams.map { stream in
            let format = try HAL.read(stream, HAL.address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
            do { try HAL.validateFloat(format, rate: sampleRate) }
            catch { throw AudioFailure("设备 \(id)（\(name)）\(error.localizedDescription)") }
            let physical = try? HAL.read(stream, HAL.address(kAudioStreamPropertyPhysicalFormat), AudioStreamBasicDescription())
            let physicalDescription = physical.map { "，物理 \(HAL.describeFormat($0))" } ?? ""
            return "流 \(stream) 虚拟 \(HAL.describeFormat(format))\(physicalDescription)"
        }
    }
}

public struct DelayBaseline: Equatable, Sendable {
    public static let maximumMilliseconds = Int(RT_DELAY_MAX_MS)
    public let milliseconds: Int
    public let clipped: Bool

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
