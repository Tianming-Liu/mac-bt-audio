import CAudioRT
import CoreAudio
import Darwin
import Testing

@Test(arguments: [(-5000.0, false), (-500.0, false), (500.0, false),
                  (4500.0, false), (5000.0, false), (5000.0, true)])
func mixedRateRouteKeepsCaptureWatermark(ppm: Double, stall: Bool) throws {
    let nominal = 48_000.0
    let outputRate = 44_100.0
    let block: UInt32 = 512
    let actualOutput = outputRate / (1 + ppm * 1e-6)
    let route = try #require(rt_route_create(outputRate, 0, 0, 1))
    defer { rt_route_destroy(route) }
    let reference = try #require(rt_route_create(nominal, 94, 0, 1))
    defer { rt_route_destroy(reference) }
    let commonLead = 0.04
    try #require(rt_route_configure(route, nominal, commonLead + Double(block) / outputRate))
    try #require(rt_route_configure(reference, nominal, commonLead + Double(block) / nominal))
    let capture = try #require([Optional(route), Optional(reference)].withUnsafeBufferPointer {
        rt_capture_create($0.baseAddress, 2, nominal)
    })
    defer { rt_capture_destroy(capture) }
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)

    func stamp(_ seconds: Double, sample: Double) -> AudioTimeStamp {
        var stamp = AudioTimeStamp()
        stamp.mFlags = [.hostTimeValid, .sampleTimeValid, .rateScalarValid]
        stamp.mHostTime = 1 + UInt64(seconds * ticksPerSecond)
        stamp.mSampleTime = sample
        stamp.mRateScalar = 1
        return stamp
    }

    let input = UnsafeMutablePointer<Float>.allocate(capacity: Int(block) * 2)
    let output = UnsafeMutablePointer<Float>.allocate(capacity: Int(block) * 2)
    input.initialize(repeating: 0.25, count: Int(block) * 2)
    defer { input.deallocate(); output.deallocate() }
    func buffer(_ data: UnsafeMutablePointer<Float>) -> AudioBufferList {
        AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: block * 8, mData: data))
    }
    var captured = buffer(input)
    var rendered = buffer(output)
    var inFrames = 0.0
    var outFrames = 0.0
    var referenceFrames = 0.0
    var startupLevel: Double?
    var peakSteadyRelativeWatermarkError = 0.0
    var steadyLevels: [Double] = []
    var windowSum = 0.0
    var windowCount = 0
    var windowEnd = 4.0
    var targetBeforeStall: UInt32?
    while min(inFrames / nominal, outFrames / actualOutput) < 96 {
        let inputTime = inFrames / nominal
        let outputTime = outFrames / actualOutput
        let referenceTime = referenceFrames / nominal
        if inputTime <= min(outputTime, referenceTime) {
            var time = stamp(inputTime, sample: inFrames)
            _ = rt_capture_io(0, &time, &captured, &time, nil, nil, UnsafeMutableRawPointer(capture))
            inFrames += Double(block)
        } else if referenceTime <= outputTime {
            var now = stamp(referenceTime, sample: referenceFrames)
            var time = stamp(referenceTime + Double(block) / nominal, sample: referenceFrames)
            _ = rt_route_io(0, &now, nil, nil, &rendered, &time, UnsafeMutableRawPointer(reference))
            referenceFrames += Double(block)
        } else {
            if stall && outputTime >= 25 && targetBeforeStall == nil {
                targetBeforeStall = rt_route_stats(route).target_frames
                outFrames += 14 * Double(block)
                continue
            }
            var now = stamp(outputTime, sample: outFrames)
            // The HAL presentation timeline reports +513 ppm, independent of buffer cadence.
            let presentation = outputTime + Double(block) / outputRate
            var time = stamp(presentation, sample: presentation * outputRate * 1.000513)
            _ = rt_route_io(0, &now, nil, nil, &rendered, &time, UnsafeMutableRawPointer(route))
            outFrames += Double(block)
            let stats = rt_route_stats(route)
            if stats.running {
                windowSum += Double(stats.level) * 1e3 / nominal
                windowCount += 1
            }
            if outputTime > 48 {
                let other = rt_route_stats(reference)
                let error = Double(stats.filtered_frames) - Double(stats.target_frames)
                let otherError = Double(other.filtered_frames) - Double(other.target_frames)
                peakSteadyRelativeWatermarkError = max(peakSteadyRelativeWatermarkError, abs(error - otherError) * 1e3 / nominal)
            }
            if outputTime >= windowEnd {
                let mean = windowSum / Double(windowCount)
                if windowEnd == 4 { startupLevel = mean }
                if windowEnd > 48 { steadyLevels.append(mean) }
                windowSum = 0
                windowCount = 0
                windowEnd += 4
            }
        }
    }

    let stats = rt_route_stats(route)
    let target = Double(stats.target_frames) * 1e3 / nominal
    let startup = try #require(startupLevel)
    let cadence = rt_capture_cadence(capture)
    #expect(abs(Double(cadence.callbacks_millihz) / 1000 - nominal / Double(block)) < 0.01)
    #expect(abs(cadence.ppm) < 2)
    #expect(abs(Double(stats.output_ppm) - (actualOutput / outputRate - 1) * 1e6) < 2)
    #expect(abs(Double(stats.correction_ppm) - ppm) < 300)
    #expect(abs(Double(stats.filtered_frames) * 1e3 / nominal - target) < 2)
    #expect(abs(target - startup) < 10)
    let other = rt_route_stats(reference)
    #expect(other.running && stats.running)
    #expect(other.underruns == 0 && other.overflows == 0 && other.resyncs == 0)
    #expect(peakSteadyRelativeWatermarkError < 2)
    #expect(stats.underruns == 0 && stats.overflows == 0)
    #expect(stats.resyncs == (stall ? 1 : 0))
    if let targetBeforeStall { #expect(stats.target_frames == targetBeforeStall) }
    #expect(steadyLevels.allSatisfy { abs($0 - target) < 5 })
    #expect((steadyLevels.max() ?? .infinity) - (steadyLevels.min() ?? 0) < 2)
}
