import CAudioRT
import CoreAudio
import Darwin
import Testing
@testable import MacBTAudioCore

// Real built-in properties from this Mac; Bluetooth values are a deterministic fixture,
// not measurements of a connected headset.
@Test(arguments: [0, 37, 500])
func builtInSpeakerArrivesWithLaterBluetooth(manual: Int) throws {
    let rate = 48_000.0
    let latencies = [
        DeviceLatency(device: 60, stream: 690, safety: 48, buffer: 512, sampleRate: rate),
        DeviceLatency(device: 9600, stream: 0, safety: 0, buffer: 1024, sampleRate: rate),
    ]
    let baseline = DelayBaseline.align(latencies.map(\.totalMilliseconds))
    #expect(baseline.map(\.milliseconds) == [194, 0])
    let delays = [baseline[0].addingManual(manual), baseline[1].addingManual(nil)]
    let routes = try delays.map { try #require(rt_route_create(rate, UInt32($0), 0, 1)) }
    defer { routes.forEach { rt_route_destroy($0) } }
    let captureFrames = 512
    let commonLead = max(0.04, 2 * (Double(captureFrames) / rate +
        latencies.map { $0.schedulingMilliseconds / 1000 }.max()!))
    for i in routes.indices {
        try #require(rt_route_configure(routes[i], rate,
            commonLead + latencies[i].schedulingMilliseconds / 1000))
    }
    let capture = try #require(routes.map(Optional.some).withUnsafeBufferPointer {
        rt_capture_create($0.baseAddress, UInt32($0.count), rate)
    })
    defer { rt_capture_destroy(capture) }
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticks = 1e9 * Double(timebase.denom) / Double(timebase.numer)
    func stamp(_ time: Double) -> AudioTimeStamp {
        var value = AudioTimeStamp()
        value.mFlags = [.hostTimeValid]
        value.mHostTime = UInt64((time + 1) * ticks)
        return value
    }
    func buffer(_ data: UnsafeMutablePointer<Float>, _ count: Int) -> AudioBufferList {
        AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(count * 8), mData: data))
    }
    let input = UnsafeMutablePointer<Float>.allocate(capacity: captureFrames * 2)
    let output = UnsafeMutablePointer<Float>.allocate(capacity: 1024 * 2)
    defer { input.deallocate(); output.deallocate() }
    var nextCapture = 0.0
    // Deliberately different output callback phase and buffer quantum.
    var nextOutput = [0.003, 0.007]
    var sourceIndex = 0
    var peaks = [Float(0), Float(0)]
    var arrivals = [0.0, 0.0]
    while min(nextCapture, nextOutput.min()!) < 2 {
        if nextCapture <= nextOutput.min()! {
            for frame in 0..<captureFrames {
                let value: Float = sourceIndex + frame == 12_000 ? 1 : 0
                input[2 * frame] = value
                input[2 * frame + 1] = value
            }
            var data = buffer(input, captureFrames)
            var now = stamp(nextCapture)
            // Tap frames refer to an earlier input block, shared by both outputs.
            var time = stamp(nextCapture - Double(captureFrames) / rate)
            _ = rt_capture_io(0, &now, &data, &time, nil, nil, UnsafeMutableRawPointer(capture))
            sourceIndex += captureFrames
            nextCapture += Double(captureFrames) / rate
        } else {
            let i = nextOutput[0] <= nextOutput[1] ? 0 : 1
            let frames = Int(latencies[i].buffer)
            let handoff = nextOutput[i] + latencies[i].schedulingMilliseconds / 1000
            var now = stamp(nextOutput[i])
            var time = stamp(handoff)
            var data = buffer(output, frames)
            _ = rt_route_io(0, &now, nil, nil, &data, &time, UnsafeMutableRawPointer(routes[i]))
            for frame in 0..<frames where abs(output[2 * frame]) > peaks[i] {
                peaks[i] = abs(output[2 * frame])
                arrivals[i] = handoff + Double(frame) / rate +
                    latencies[i].milliseconds(latencies[i].device + latencies[i].stream) / 1000
            }
            nextOutput[i] += Double(frames) / rate
        }
    }
    #expect(peaks.allSatisfy { $0 > 0.1 })
    // Integer-ms rounding plus sub-frame start rounding remains below one ms.
    #expect(abs((arrivals[0] - arrivals[1]) * 1000 - Double(manual)) < 1)
    let stats = routes.map { rt_route_stats($0) }
    #expect(stats.allSatisfy { $0.running && $0.underruns == 0 && $0.overflows == 0 && $0.resyncs == 0 })
    // Both rings retain the common capture lead; the separate delay line supplies alignment.
    #expect(abs(Double(stats[0].target_frames) - Double(stats[1].target_frames)) < 1024)
}
