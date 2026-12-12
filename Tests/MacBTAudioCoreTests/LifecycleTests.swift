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
