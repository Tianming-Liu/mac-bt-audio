import CAudioRT
import CoreAudio
import Testing
@testable import MacBTAudioCore

private func pcm(planar: Bool) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                mFormatFlags: kAudioFormatFlagsNativeFloatPacked |
                                    (planar ? kAudioFormatFlagIsNonInterleaved : 0),
                                mBytesPerPacket: planar ? 4 : 8, mFramesPerPacket: 1,
                                mBytesPerFrame: planar ? 4 : 8, mChannelsPerFrame: 2,
                                mBitsPerChannel: 32, mReserved: 0)
}

@Test func rejectsUnsupportedPCM() throws {
    try HAL.validateFloat(pcm(planar: true), rate: 48000)
    try HAL.validateFloat(pcm(planar: false), rate: 48000)
    var wrongPacket = pcm(planar: false)
    wrongPacket.mBytesPerPacket = 4
    #expect(throws: AudioFailure.self) { try HAL.validateFloat(wrongPacket, rate: 48000) }
    for bits: UInt32 in [16, 32] {
        var integer = pcm(planar: false)
        integer.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        integer.mBitsPerChannel = bits
        integer.mBytesPerFrame = bits / 4
        integer.mBytesPerPacket = integer.mBytesPerFrame
        #expect(throws: AudioFailure.self) { try HAL.validateFloat(integer, rate: 48000) }
    }
}

private func stereoBuffers(planar: Bool, first: UnsafeMutablePointer<Float>,
                           second: UnsafeMutablePointer<Float>, frames: UInt32) -> UnsafeMutableAudioBufferListPointer {
    let buffers = AudioBufferList.allocate(maximumBuffers: planar ? 2 : 1)
    buffers[0] = AudioBuffer(mNumberChannels: planar ? 1 : 2,
                             mDataByteSize: frames * (planar ? 4 : 8), mData: first)
    if planar {
        buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: second)
    }
    return buffers
}

@Test(arguments: [false, true], [false, true])
func stereoIOPreservesChannels(inputPlanar: Bool, outputPlanar: Bool) throws {
    let rate = 48000.0
    let frames: UInt32 = 512
    let route = try #require(rt_route_create(rate, 0, 0, 1))
    defer { rt_route_destroy(route) }
    try #require(rt_route_configure(route, rate, 0.020))
    let capture = try #require([Optional(route)].withUnsafeBufferPointer {
        rt_capture_create($0.baseAddress, 1, rate)
    })
    defer { rt_capture_destroy(capture) }
    let input = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
    let output = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
    defer { input.deallocate(); output.deallocate() }
    let inputRight = input + 512
    let outputRight = output + 512
    for i in 0..<Int(frames) {
        input[i * (inputPlanar ? 1 : 2)] = 0.375
        (inputPlanar ? inputRight : input + 1)[i * (inputPlanar ? 1 : 2)] = -0.625
    }
    let captured = stereoBuffers(planar: inputPlanar, first: input, second: inputRight, frames: frames)
    let rendered = stereoBuffers(planar: outputPlanar, first: output, second: outputRight, frames: frames)
    defer { captured.unsafeMutablePointer.deallocate(); rendered.unsafeMutablePointer.deallocate() }
    let captureContext = UnsafeMutableRawPointer(capture)
    let routeContext = UnsafeMutableRawPointer(route)
    let validBytes = captured[0].mDataByteSize
    captured[0].mDataByteSize -= 1
    _ = rt_capture_io(0, nil, captured.unsafePointer, nil, nil, nil, captureContext)
    #expect(rt_capture_frames(capture) == 0)
    #expect(rt_capture_buffers(capture).invalid_callbacks == 1)
    captured[0].mDataByteSize = validBytes

    for _ in 0..<16 {
        _ = rt_capture_io(0, nil, captured.unsafePointer, nil, nil, nil, captureContext)
        _ = rt_route_io(0, nil, nil, nil, rendered.unsafeMutablePointer, nil, routeContext)
    }
    let stride = outputPlanar ? 1 : 2
    let right = outputPlanar ? outputRight : output + 1
    #expect((0..<Int(frames)).allSatisfy { abs(output[$0 * stride] - 0.375) < 1e-6 })
    #expect((0..<Int(frames)).allSatisfy { abs(right[$0 * stride] + 0.625) < 1e-6 })
    let stats = rt_route_stats(route)
    #expect(stats.buffers.buffers == (outputPlanar ? 2 : 1))
    #expect(stats.buffers.left_stride == stride && stats.buffers.right_stride == stride)
    #expect(stats.buffers.frames == frames && stats.buffers.invalid_callbacks == 0)
    #expect(stats.output_callbacks == 16)
    #expect(stats.output_frames == UInt64(frames) * 16)
    #expect(stats.output_audible_frames >= UInt64(frames))
    #expect(stats.output_audible_frames < stats.output_frames)
    #expect(abs(stats.peak - 0.625) < 0.0001)
    rendered[0].mDataByteSize -= 1
    _ = rt_route_io(0, nil, nil, nil, rendered.unsafeMutablePointer, nil, routeContext)
    #expect(rt_route_stats(route).level == stats.level)
    #expect(rt_route_stats(route).buffers.invalid_callbacks == 1)
    #expect(rt_route_stats(route).output_callbacks == 17)
    #expect(rt_route_stats(route).output_frames == stats.output_frames)
    #expect(rt_route_stats(route).output_audible_frames == stats.output_audible_frames)
    #expect(output[0] == 0 && right[0] == 0)
}
