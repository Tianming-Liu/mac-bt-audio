import CAudioRT
import Dispatch
import Testing

private func stereo(_ value: Float) -> RTFrame {
    RTFrame(left: value, right: -value)
}

@Test func ringWrapFullEmptyAndReset() throws {
    #expect(rt_atomics_lock_free())
    #expect(rt_ring_create(5) == nil)
    let ring = try #require(rt_ring_create(4))
    defer { rt_ring_destroy(ring) }
    for i in 0..<4 { #expect(rt_ring_write(ring, stereo(Float(i)))) }
    #expect(rt_ring_level(ring) == 4)
    #expect(!rt_ring_write(ring, stereo(100)))
    var frame = RTFrame()
    #expect(rt_ring_read(ring, &frame))
    #expect(frame.left == 0)
    #expect(rt_ring_write(ring, stereo(4)))
    for i in 1...4 {
        #expect(rt_ring_read(ring, &frame))
        #expect(frame.left == Float(i) && frame.right == -Float(i))
    }
    #expect(!rt_ring_read(ring, &frame))
    #expect(rt_ring_overflows(ring) == 1)
    #expect(rt_ring_underruns(ring) == 1)
    #expect(rt_ring_write(ring, stereo(5)))
    rt_ring_reset(ring)
    #expect(rt_ring_level(ring) == 0)
    #expect(rt_ring_overflows(ring) == 0 && rt_ring_underruns(ring) == 0)
}

private struct ConcurrentRing: @unchecked Sendable {
    // The pointer is shared only through the C SPSC API, with one thread per role.
    let pointer: OpaquePointer
}

@Test func ringConcurrentProducerConsumer() throws {
    let ring = ConcurrentRing(pointer: try #require(rt_ring_create(256)))
    defer { rt_ring_destroy(ring.pointer) }
    let frames = 100_000
    DispatchQueue.concurrentPerform(iterations: 2) { role in
        if role == 0 {
            for i in 0..<frames {
                while !rt_ring_write(ring.pointer, stereo(Float(i))) {}
            }
        } else {
            var frame = RTFrame()
            var ordered = true
            for i in 0..<frames {
                while !rt_ring_read(ring.pointer, &frame) {}
                ordered = ordered && frame.left == Float(i) && frame.right == -Float(i)
            }
            #expect(ordered)
        }
    }
    #expect(rt_ring_level(ring.pointer) == 0)
}

@Test(arguments: [44_100.0, 48_000.0])
func rateConversion(inputRate: Double) throws {
    let outputRate = inputRate == 44_100 ? 48_000.0 : 44_100.0
    let ring = try #require(rt_ring_create(8192))
    defer { rt_ring_destroy(ring) }
    let written = 8192
    for i in 0..<written { _ = rt_ring_write(ring, stereo(Float(i))) }
    var state = rt_resampler_init(inputRate, outputRate)
    var frame = RTFrame()
    let rendered = 4000
    var maxError: Float = 0
    for i in 0..<rendered {
        guard rt_resampler_read(&state, ring, &frame) else {
            Issue.record("可用帧不足")
            return
        }
        let expected = Float(Double(i) * inputRate / outputRate)
        maxError = max(maxError, abs(frame.left - expected), abs(frame.right + expected))
    }
    #expect(maxError < 0.001)
    #expect(abs(Double(written) - Double(rt_ring_level(ring)) - Double(rendered) * inputRate / outputRate) <= 1)
}

@Test(arguments: [-500.0, 500.0])
func compensateDrift(ppm: Double) throws {
    let ring = try #require(rt_ring_create(4096))
    defer { rt_ring_destroy(ring) }
    let fill = 2048
    for _ in 0..<fill { _ = rt_ring_write(ring, stereo(1)) }
    let rate = 48_000.0
    var state = rt_resampler_init(rate, rate)
    rt_resampler_adjust(&state, 7, 1)
    #expect(state.ppm == 0)
    rt_resampler_adjust(&state, ppm, 0.1)
    #expect(abs(state.ppm) == 30)
    for _ in 0..<3 { rt_resampler_adjust(&state, ppm, 1) }
    #expect(state.ppm == ppm)

    let quantum = 480
    let ratio = 1 + ppm * 1e-6
    var written = 0
    var frame = RTFrame()
    for block in 1...500 {
        let expected = Int((Double(block * quantum) * ratio).rounded(.down))
        for _ in written..<expected { _ = rt_ring_write(ring, stereo(1)) }
        written = expected
        for _ in 0..<quantum { _ = rt_resampler_read(&state, ring, &frame) }
    }
    #expect(abs(Int(rt_ring_level(ring)) - fill) <= 1)
    #expect(rt_ring_underruns(ring) == 0 && rt_ring_overflows(ring) == 0)
    rt_resampler_adjust(&state, ppm > 0 ? 90_000 : -90_000, 10)
    #expect(abs(state.ppm) == 1500)
}

@Test(arguments: [0, 1, 300])
func delayImpulse(ms: Int) throws {
    let delay = try #require(rt_delay_create(48_000, UInt32(ms)))
    defer { rt_delay_destroy(delay) }
    let impulse = ms * 48
    var detected: [Int] = []
    for frame in 0...(impulse + 2) {
        let output = rt_delay_process(delay, stereo(frame == 0 ? 1 : 0))
        if output.left != 0 {
            detected.append(frame)
            #expect(output.left == 1 && output.right == -1)
        }
    }
    #expect(detected == [impulse])
}

@Test func delayChangeUsesBothReadHeads() throws {
    let delay = try #require(rt_delay_create(1000, 0))
    defer { rt_delay_destroy(delay) }
    for frame in 0..<20 { _ = rt_delay_process(delay, stereo(Float(frame))) }
    rt_delay_set(delay, 10)
    for step in 1...10 {
        let value = Float(19 + step)
        let output = rt_delay_process(delay, stereo(value))
        #expect(abs(output.left - (value - Float(step))) < 0.001)
        #expect(output.right == -output.left)
    }
    #expect(rt_delay_process(delay, stereo(30)).left == 20)
}

@Test func gainRampAndMute() {
    var gain = RTGain()
    rt_gain_set(&gain, 1, 4)
    #expect((0..<4).map { _ in rt_gain_next(&gain) } == [0.25, 0.5, 0.75, 1])
    rt_gain_set(&gain, 0, 4)
    #expect(rt_gain_next(&gain) == 0.75)
    rt_gain_set(&gain, 0, 4)
    #expect((0..<4).map { _ in rt_gain_next(&gain) } == [0.5, 0.25, 0, 0])
    rt_gain_set(&gain, 0.5, 4)
    #expect((0..<4).map { _ in rt_gain_next(&gain) } == [0.125, 0.25, 0.375, 0.5])
}
