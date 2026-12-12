import Testing
@testable import MacBTAudioCore

@Test func latencyBaseline() {
    let alignment = DelayBaseline.align([15.2, 230.6, 610.4, 611.1])
    #expect(alignment.map(\.milliseconds) == [500, 381, 1, 0])
    #expect(alignment.map(\.clipped) == [true, false, false, false])
    #expect(DelayBaseline.align([]).isEmpty)
    #expect(DelayBaseline.align([8, 8]).map(\.milliseconds) == [0, 0])
    #expect(DelayBaseline.align([0, 500]).map(\.clipped) == [false, false])
}
