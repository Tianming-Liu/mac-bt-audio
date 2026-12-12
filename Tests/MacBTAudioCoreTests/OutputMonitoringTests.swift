import CoreAudio
import Testing
@testable import MacBTAudioCore

private let headset = OutputDevice(id: 106, name: "测试耳机", uid: "test:output", transport: "Bluetooth",
                                   isDefault: false, bufferChannels: [2],
                                   latency: DeviceLatency(device: 0, stream: 0, safety: 0, buffer: 512, sampleRate: 48_000),
                                   streams: [107], left: 0, right: 1)

@Test func unchangedOutputPropertyKeepsSessionRunning() throws {
    #expect(try outputPropertyChange("标称采样率", previous: 48_000.0, read: { 48_000.0 }) == nil)
    #expect(try outputPropertyChange("缓冲帧数", previous: UInt32(512), read: { 512 }) == nil)
    #expect(try outputPropertyChange("输出流列表", previous: [107], read: { [107] }) == nil)
    #expect(try outputPropertyChange("输出声道配置", previous: [2], read: { [2] }) == nil)
    #expect(try outputPropertyChange("立体声首选声道", previous: [0, 1], read: { [0, 1] }) == nil)
    #expect(try outputDisconnection(headset, readAlive: { 1 }) == nil)
}

@Test func changedOutputPropertyReportsBothValues() throws {
    let change = try outputPropertyChange("缓冲帧数", previous: UInt32(512), read: { 256 })
    let reason = try #require(change)
    #expect(reason.contains("512"))
    #expect(reason.contains("256"))
}

@Test func virtualFormatComparesSemanticFields() throws {
    var format = AudioStreamBasicDescription()
    format.mSampleRate = 48_000
    format.mFramesPerPacket = 1
    let previous = StreamFormat(value: format)
    format.mReserved = 42
    #expect(try outputPropertyChange("虚拟格式", previous: previous, read: { StreamFormat(value: format) }) == nil)
    format.mFramesPerPacket = 2
    let change = try outputPropertyChange("虚拟格式", previous: previous, read: { StreamFormat(value: format) })
    let reason = try #require(change)
    #expect(reason.contains("1 frames/packet"))
    #expect(reason.contains("2 frames/packet"))
}

@Test(arguments: [kAudioHardwareBadDeviceError, kAudioHardwareBadObjectError])
func unavailableDeviceReportsExactOSStatus(status: OSStatus) throws {
    let disconnection = try outputDisconnection(headset, readAlive: {
        throw HALError(operation: "读取 DeviceIsAlive", status: status)
    })
    let reason = try #require(disconnection)
    #expect(reason.contains("106"))
    #expect(reason.contains("OSStatus \(status)"))
}

@Test(arguments: [true, false])
@MainActor func missingOutputRequiresConfirmation(persistent: Bool) throws {
    var present = false
    var scheduled: [@MainActor () -> Void] = []
    var failures: [String] = []
    var diagnostics: [String] = []
    let monitor = OutputDeviceListMonitor(
        devices: [headset], readList: { present ? [headset.id] : [] }, readAlive: { _ in 1 },
        report: { diagnostics.append($0) }, invalidate: { failures.append($0) },
        schedule: { scheduled.append($0) }
    )
    monitor.notification()
    monitor.notification()
    #expect(failures.isEmpty)
    #expect(scheduled.count == 1)
    let diagnostic = try #require(diagnostics.first)
    #expect(diagnostic.contains("106"))
    #expect(diagnostic.contains(headset.name))
    #expect(diagnostic.contains(headset.uid))
    present = !persistent
    let confirm = try #require(scheduled.first)
    confirm()
    #expect(failures.count == (persistent ? 1 : 0))
    if persistent {
        let failure = try #require(failures.first)
        #expect(failure.contains(headset.uid))
        #expect(failure.contains("CoreAudio 输出端点"))
    }
}

@Test(arguments: [true, false])
@MainActor func unreadableOutputListRequiresEvidenceOfDisconnection(alive: Bool) throws {
    let status = kAudioHardwareBadPropertySizeError
    var scheduled: (@MainActor () -> Void)?
    var failures: [String] = []
    var diagnostics: [String] = []
    let monitor = OutputDeviceListMonitor(
        devices: [headset], readList: { throw HALError(operation: "读取 CoreAudio 列表", status: status) },
        readAlive: { _ in alive ? 1 : 0 }, report: { diagnostics.append($0) },
        invalidate: { failures.append($0) }, schedule: { scheduled = $0 }
    )
    monitor.notification()
    #expect(failures.isEmpty)
    let confirm = try #require(scheduled)
    confirm()
    #expect(failures.count == (alive ? 0 : 1))
    let diagnostic = try #require(diagnostics.first)
    #expect(diagnostic.contains("OSStatus \(status)"))
    if !alive {
        let failure = try #require(failures.first)
        #expect(failure.contains("DeviceIsAlive = 0"))
    }
}

@Test func wordsRetriesAfterPropertyGrows() throws {
    var sizeReads = 0
    let result = try HAL.words(HAL.system, HAL.address(kAudioHardwarePropertyDevices), readSize: { _, _, size in
        sizeReads += 1
        size = sizeReads == 1 ? 4 : 8
        return noErr
    }, readData: { _, _, size, data in
        guard size == 8 else { return kAudioHardwareBadPropertySizeError }
        let words = data.assumingMemoryBound(to: UInt32.self)
        words[0] = 95
        words[1] = 106
        return noErr
    })
    #expect(result == [95, 106])
    #expect(sizeReads == 2)
}

@Test(arguments: [kAudioHardwareBadPropertySizeError, kAudioHardwareUnspecifiedError])
func wordsBoundsRetriesToSizeErrors(status: OSStatus) throws {
    var sizeReads = 0
    let error = try #require(throws: HALError.self) {
        try HAL.words(HAL.system, HAL.address(kAudioHardwarePropertyDevices), readSize: { _, _, _ in
            sizeReads += 1
            return status
        }, readData: { _, _, _, _ in
            Issue.record("读取属性大小失败后不应读取数据")
            return noErr
        })
    }
    #expect(error.status == status)
    #expect(sizeReads == (status == kAudioHardwareBadPropertySizeError ? 3 : 1))
}
