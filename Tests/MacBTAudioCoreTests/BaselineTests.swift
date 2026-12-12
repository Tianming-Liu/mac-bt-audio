import Testing
@testable import MacBTAudioCore

@Test func latencyBaseline() {
    let alignment = DelayBaseline.align([15.2, 100.6, 400.4, 401.1])
    #expect(alignment.map(\.milliseconds) == [300, 300, 1, 0])
    #expect(alignment.map(\.clipped) == [true, true, false, false])
    #expect(DelayBaseline.align([]).isEmpty)
    #expect(DelayBaseline.align([8, 8]).map(\.milliseconds) == [0, 0])
    #expect(DelayBaseline.align([0, 300]).map(\.clipped) == [false, false])
}
