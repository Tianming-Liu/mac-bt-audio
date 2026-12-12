import CoreAudio
import Testing
@testable import MacBTAudioCore

private enum SimulatedFailure: Error { case setup, cleanup }

@Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
func partialStartRollsBackInOrder(failureAt: Int) {
    let lifecycle = Lifecycle()
    var events: [String] = []
    let setup: [(Lifecycle.Phase, String)] = [
        (.releaseMemory, "释放输出"),
        (.unregister, "注销输出"),
        (.stopOutputs, "停止输出"),
        (.destroyTap, "销毁 Tap"),
        (.destroyAggregate, "销毁 Aggregate"),
        (.releaseMemory, "释放采集"),
        (.unregister, "注销采集"),
        (.unregister, "注销监听"),
        (.stopCapture, "停止采集"),
        (.unregister, "注销设备监听"),
    ]

    do {
        try lifecycle.start {
            for (step, entry) in setup.enumerated() {
                if step == failureAt { throw SimulatedFailure.setup }
                lifecycle.onClose(entry.0) { events.append(entry.1) }
            }
        }
        #expect(failureAt == setup.count)
        #expect(events.isEmpty)
        #expect(lifecycle.close().isEmpty)
    } catch {
        #expect(failureAt < setup.count)
        #expect(error is SimulatedFailure)
    }

    let expected = [
        (8, "停止采集"), (2, "停止输出"), (9, "注销设备监听"), (7, "注销监听"),
        (6, "注销采集"), (1, "注销输出"), (4, "销毁 Aggregate"), (3, "销毁 Tap"),
        (5, "释放采集"), (0, "释放输出"),
    ].filter { $0.0 < failureAt }.map { $0.1 }
    #expect(events == expected)
    #expect(lifecycle.close().isEmpty)
    #expect(events == expected)
}

@Test func cleanupContinuesAfterFailure() {
    let lifecycle = Lifecycle()
    var destroyed = false
    lifecycle.onClose(.stopCapture) { throw SimulatedFailure.cleanup }
    lifecycle.onClose(.destroyTap) { destroyed = true }
    #expect(lifecycle.close().count == 1)
    #expect(destroyed)
    #expect(lifecycle.close().isEmpty)
}

@Test(arguments: [noErr, kAudioHardwareNotRunningError, kAudioHardwareBadDeviceError, kAudioHardwareBadObjectError])
func stopAllowsUnavailableIOProc(status: OSStatus) throws {
    try checkIOStop(status, device: 42)
}

@Test func stopReportsUnexpectedFailure() throws {
    let status = kAudioHardwareUnspecifiedError
    let error = try #require(throws: HALError.self) {
        try checkIOStop(status, device: 42)
    }
    #expect(error.status == status)
    #expect(error.operation.contains("42"))
}

@Test func ownProcessRetriesUnknownProcess() throws {
    var attempts = 0
    var waits = 0
    let process = try HAL.ownProcess(lookup: { pid in
        #expect(pid == getpid())
        attempts += 1
        return attempts < 3 ? AudioObjectID(kAudioObjectUnknown) : 42
    }, wait: { waits += 1 })
    #expect(process == 42)
    #expect(attempts == 3)
    #expect(waits == 2)
}

@Test func ownProcessTimesOutWhenProcessRemainsUnknown() throws {
    var attempts = 0
    let error = try #require(throws: AudioFailure.self) {
        try HAL.ownProcess(lookup: { _ in
            attempts += 1
            return AudioObjectID(kAudioObjectUnknown)
        })
    }
    #expect(attempts > 1)
    #expect(error.message.contains("300 毫秒"))
    #expect(error.message.contains("PID \(getpid())"))
}

@Test func ownProcessPropagatesLookupFailureImmediately() {
    #expect(throws: SimulatedFailure.setup) {
        try HAL.ownProcess(lookup: { _ in throw SimulatedFailure.setup },
                           wait: { Issue.record("查询失败后不应重试") })
    }
}
