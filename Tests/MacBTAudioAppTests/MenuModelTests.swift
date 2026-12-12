import CAudioRT
import CoreAudio
import Testing
@testable import MacBTAudioApp
@testable import MacBTAudioCore

private func output(_ uid: String, id: AudioDeviceID, latency: UInt32 = 0) -> OutputDevice {
    OutputDevice(id: id, name: uid, uid: uid, transport: "Bluetooth",
                 isDefault: false, bufferChannels: [2],
                 latency: DeviceLatency(device: latency, stream: 0, safety: 0, buffer: 0, sampleRate: 48_000),
                 streams: [], left: 0, right: 1)
}

private func hardwareStatus(_ device: OutputDevice) -> OutputHardwareStatus {
    OutputHardwareStatus(muted: device.uid == "headset", virtualMainVolume: nil,
                         mainVolumeScalar: 0.04, runningSomewhere: nil, streams: [])
}

@MainActor
private final class TestSession: SessionControlling {
    enum Change: Equatable {
        case volume(Int, AudioDeviceID), mute(Bool, AudioDeviceID), delay(Int?, AudioDeviceID)
    }

    var captureStatus: CaptureStatus?
    var startError: AudioFailure?
    var statuses: [RouteStatus] = []
    var started: [AudioDeviceID] = []
    var changes: [Change] = []
    var invalidation: ((String) -> Void)?

    func start(devices: [OutputDevice], allowSingle: Bool, onInvalidation: @escaping (String) -> Void) throws {
        if let startError { throw startError }
        started = devices.map(\.id)
        invalidation = onInvalidation
    }

    func stop() -> [String] {
        started = []
        invalidation = nil
        return []
    }

    func setVolume(_ value: Int, device id: AudioDeviceID) throws { changes.append(.volume(value, id)) }
    func setMuted(_ muted: Bool, device id: AudioDeviceID) throws { changes.append(.mute(muted, id)) }
    func setDelay(_ milliseconds: Int?, device id: AudioDeviceID) throws { changes.append(.delay(milliseconds, id)) }

    func invalidate(_ reason: String) {
        let report = invalidation
        _ = stop()
        report?(reason)
    }
}

@Test @MainActor func permissionDeniedShowsGuidanceAndKeepsSelection() throws {
    try withPreferences { _, store in
        let session = TestSession()
        session.startError = AudioFailure("系统音频录制权限被拒绝。\(capturePermissionHelp)")
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        model.start()

        #expect(!model.isRunning)
        #expect(model.isSelected("headset"))
        #expect(model.permissionHint?.contains("屏幕与系统音频录制") == true)
        #expect(model.message?.contains("重新打开 MacBTAudio") == true)
    }
}

@Test @MainActor func silentRunShowsGuidanceAfterFiveSecondsAndClearsWhenAudible() throws {
    try withPreferences { _, store in
        let session = TestSession()
        func capture(audibleFrames: UInt64) -> CaptureStatus {
            CaptureStatus(formats: [], buffers: PCMBufferStatus(RTBufferStats()), sampleRate: 48_000,
                          measuredSampleRate: nil, callbacksPerSecond: nil, frames: 240_000,
                          audibleFrames: audibleFrames)
        }

        session.captureStatus = capture(audibleFrames: 0)
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        model.start()
        model.sampleStatus(now: .now + .seconds(4))
        #expect(model.permissionHint == nil)

        let afterFiveSeconds = ContinuousClock.now + .seconds(5)
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.permissionHint?.contains("尚未采集到有声帧") == true)

        session.captureStatus = capture(audibleFrames: 1)
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.permissionHint == nil)
    }
}

@Test @MainActor func restoresOfflineSelectionAfterReconnectWithNewID() throws {
    try withPreferences { _, store in
        var online = [output("speaker", id: 1), output("headset", id: 2)]
        let session = TestSession()
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        #expect(model.hardwareWarnings.isEmpty)
        model.setSelected(true, uid: "headset")
        #expect(model.hardwareWarnings["headset"] == "系统已静音")
        model.setVolume(37, uid: "headset")
        model.start()
        #expect(model.isRunning)
        #expect(session.started == [2])

        online.removeLast()
        model.refreshDevices()
        session.invalidate("耳机已断开")
        #expect(!model.isRunning)
        #expect(model.message?.contains("耳机已断开") == true)
        #expect(model.selectedDevices.isEmpty)
        model.setSelected(true, uid: "speaker")
        #expect(model.hardwareWarnings["speaker"] == "系统音量低于 5%")
        #expect(store.load().selectedUIDs == ["speaker", "headset"])
        #expect(store.load().devices["headset"]?.volume == 37)

        online.append(output("headset", id: 15))
        model.refreshDevices()
        #expect(model.selectedDevices.map(\.uid) == ["speaker", "headset"])
        model.start()
        #expect(session.started == [1, 15])
        #expect(session.changes.contains(.volume(37, 15)))
    }
}

@Test @MainActor func appliesLiveCalibrationAndClearsRunOnFormatChange() throws {
    try withPreferences { _, store in
        let online = [output("speaker", id: 1), output("headset", id: 2, latency: 4_800)]
        let session = TestSession()
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "speaker")
        model.setSelected(true, uid: "headset")
        #expect(model.effectiveDelay(uid: "speaker") == 100)
        model.start()
        model.setSelected(false, uid: "headset")
        #expect(model.selectedDevices.count == 2)

        model.setDelay(.manual(120), uid: "speaker")
        #expect(session.changes.last == .delay(120, 1))
        model.setMuted(true, uid: "headset")
        #expect(session.changes.last == .mute(true, 2))
        model.setDelay(.automatic, uid: "speaker")
        #expect(session.changes.last == .delay(nil, 1))
        #expect(model.effectiveDelay(uid: "speaker") == 100)

        session.invalidate("采样率已变化")
        #expect(!model.isRunning)
        #expect(model.message?.contains("采样率已变化") == true)
    }
}
