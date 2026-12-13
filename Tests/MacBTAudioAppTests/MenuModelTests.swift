import CAudioRT
import CoreAudio
import Darwin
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
    var startErrors: [Error] = []
    var startAttempts = 0
    var onStart: (() -> Void)?
    var stopIssues: [String] = []
    var stopCount = 0
    var statuses: [RouteStatus] = []
    var started: [AudioDeviceID] = []
    var changes: [Change] = []
    var invalidation: ((String) -> Void)?

    func startInteractively(devices: [OutputDevice], allowSingle: Bool,
                            onInvalidation: @escaping (String) -> Void) async throws {
        startAttempts += 1
        onStart?()
        if !startErrors.isEmpty { throw startErrors.removeFirst() }
        started = devices.map(\.id)
        invalidation = onInvalidation
    }

    func stop() -> [String] {
        stopCount += 1
        started = []
        invalidation = nil
        return stopIssues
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

@MainActor
private final class TestHardware {
    var volume = 72
    var muted = true
    let canSetVolume: Bool
    let canSetMute: Bool
    var changes: [TestSession.Change] = []

    init(canSetVolume: Bool = true, canSetMute: Bool = true) {
        self.canSetVolume = canSetVolume
        self.canSetMute = canSetMute
    }

    func status(for device: OutputDevice) -> OutputHardwareStatus {
        OutputHardwareStatus(muted: muted, virtualMainVolume: Float(volume) / 100,
                             mainVolumeScalar: nil, runningSomewhere: nil, streams: [],
                             canSetVolume: canSetVolume, canSetMute: canSetMute)
    }

    func setVolume(_ volume: Int, device: OutputDevice) -> Bool {
        changes.append(.volume(volume, device.id))
        guard canSetVolume else { return false }
        self.volume = volume
        return true
    }

    func setMuted(_ muted: Bool, device: OutputDevice) -> Bool {
        changes.append(.mute(muted, device.id))
        guard canSetMute else { return false }
        self.muted = muted
        return true
    }

    func makeModel(store: PreferencesStore, session: TestSession) -> MenuModel {
        MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                  hardwareStatus: status, setHardwareVolume: setVolume, setHardwareMute: setMuted)
    }
}

@Test @MainActor func idleControlsUseHALWithoutChangingStartupGain() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let hardware = TestHardware()
        let model = hardware.makeModel(store: store, session: session)
        model.refreshDevices()
        #expect(model.displayedVolume(uid: "headset") == 72)
        #expect(model.displayedMuted(uid: "headset"))
        model.setSelected(true, uid: "headset")
        #expect(model.hardwareWarnings["headset"] == "系统已静音")

        model.setVolume(50, uid: "headset")
        model.setMuted(false, uid: "headset")

        #expect(hardware.changes == [.volume(50, 2), .mute(false, 2)])
        #expect(model.displayedVolume(uid: "headset") == 50)
        #expect(!model.displayedMuted(uid: "headset"))
        #expect(model.hardwareWarnings["headset"] == nil)
        #expect(store.load().devices["headset"] == nil)
        #expect(session.changes.isEmpty)

        await model.start()?.value
        #expect(model.isRunning)
        #expect(session.changes == [.volume(100, 2), .mute(false, 2), .delay(nil, 2)])
        #expect(model.displayedVolume(uid: "headset") == 100)
        #expect(hardware.volume == 50)
    }
}

@Test @MainActor func changingSelectionWhileRunningRestartsWithSelectedOutputs() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let online = [output("speaker", id: 1), output("headset", id: 2)]
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "speaker")
        await model.start()?.value
        #expect(session.started == [1])
        session.stopIssues = ["清理提示"]

        let addition = try #require(model.setSelected(true, uid: "headset"))
        #expect(session.stopCount == 1)
        #expect(session.started.isEmpty)
        #expect(model.isStarting)
        #expect(model.message == nil)
        #expect(store.load().selectedUIDs == ["speaker", "headset"])
        #expect(model.hardwareWarnings["headset"] == "系统已静音")
        await addition.value
        #expect(model.isRunning)
        #expect(session.startAttempts == 2)
        #expect(session.started == [1, 2])

        await model.setSelected(false, uid: "speaker")?.value
        #expect(model.isRunning)
        #expect(session.stopCount == 2)
        #expect(session.startAttempts == 3)
        #expect(session.started == [2])
        #expect(store.load().selectedUIDs == ["headset"])
        #expect(model.hardwareWarnings["speaker"] == nil)
    }
}

@Test @MainActor func deselectingLastOutputWhileRunningStopsSync() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value
        #expect(model.isRunning)
        session.stopIssues = ["恢复系统输出失败"]

        model.setSelected(false, uid: "headset")

        #expect(session.stopCount == 1)
        #expect(session.startAttempts == 1)
        #expect(session.started.isEmpty)
        #expect(model.syncState == .idle)
        #expect(!model.isRunning)
        #expect(!model.isStarting)
        #expect(model.selectedDevices.isEmpty)
        #expect(model.hardwareWarnings.isEmpty)
        #expect(store.load().selectedUIDs.isEmpty)
        #expect(model.message?.contains("恢复系统输出失败") == true)
    }
}

@Test @MainActor func startingSyncBlocksSelectionChanges() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let online = [output("speaker", id: 1), output("headset", id: 2)]
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "speaker")
        let startup = try #require(model.start())
        #expect(model.isStarting)

        model.setSelected(true, uid: "headset")
        model.setSelected(false, uid: "speaker")

        #expect(model.selectedDevices.map(\.uid) == ["speaker"])
        #expect(store.load().selectedUIDs == ["speaker"])
        await startup.value
        #expect(model.isRunning)
        #expect(session.started == [1])
        #expect(session.startAttempts == 1)
        #expect(session.stopCount == 0)
    }
}

@Test @MainActor func runningControlsPersistSoftwareGainAndStopRestoresHALDisplay() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let hardware = TestHardware()
        let model = hardware.makeModel(store: store, session: session)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value

        model.setVolume(35, uid: "headset")
        model.setMuted(true, uid: "headset")

        #expect(Array(session.changes.suffix(2)) == [.volume(35, 2), .mute(true, 2)])
        #expect(store.load().devices["headset"] == DevicePreferences(volume: 35, muted: true))
        #expect(hardware.changes.isEmpty)
        #expect(model.displayedVolume(uid: "headset") == 35)
        #expect(model.displayedMuted(uid: "headset"))

        hardware.volume = 60
        hardware.muted = false
        model.stop()
        #expect(model.displayedVolume(uid: "headset") == 60)
        #expect(!model.displayedMuted(uid: "headset"))
    }
}

@Test(arguments: [false, true]) @MainActor
func idleControlsFallBackForEachUnsupportedProperty(canSetVolume: Bool) async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let hardware = TestHardware(canSetVolume: canSetVolume, canSetMute: false)
        let model = hardware.makeModel(store: store, session: session)
        model.refreshDevices()
        #expect(model.displayedVolume(uid: "headset") == (canSetVolume ? 72 : 100))
        #expect(!model.displayedMuted(uid: "headset"))

        model.setVolume(44, uid: "headset")
        model.setMuted(true, uid: "headset")

        #expect(hardware.changes == (canSetVolume ? [.volume(44, 2)] : []))
        #expect(model.displayedVolume(uid: "headset") == 44)
        #expect(model.displayedMuted(uid: "headset"))
        let expectedVolume = canSetVolume ? 100 : 44
        #expect(store.load().devices["headset"] == DevicePreferences(volume: expectedVolume, muted: true))
        #expect(session.changes.isEmpty)

        model.setSelected(true, uid: "headset")
        await model.start()?.value
        #expect(session.changes == [.volume(expectedVolume, 2), .mute(true, 2), .delay(nil, 2)])
    }
}

@Test @MainActor func permissionDeniedShowsGuidanceAndKeepsSelection() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        session.startErrors = [CaptureStartError(HALError(operation: "启动采集 IOProc", status: kAudioDevicePermissionsError))]
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value

        #expect(!model.isRunning)
        #expect(model.isSelected("headset"))
        #expect(model.startupFailed)
        #expect(model.showsPrivacySettings)
        #expect(model.syncState == .idle)
        #expect(session.startAttempts == 1)
        #expect(model.message?.contains("重新打开 MacBTAudio") == true)
    }
}

@Test @MainActor func outputStartupFailureDoesNotOfferPrivacySettings() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        session.startErrors = [AudioFailure("分配输出缓冲区失败")]
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value

        #expect(model.startupFailed)
        #expect(model.message?.contains("分配输出缓冲区失败") == true)
        #expect(!model.showsPrivacySettings)
    }
}

@Test @MainActor func silentRunShowsGuidanceAfterFiveSecondsAndClearsWhenAudible() async throws {
    try await withPreferences { _, store in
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
        await model.start()?.value
        model.sampleStatus(now: .now + .seconds(4))
        #expect(model.permissionHint == nil)
        #expect(!model.showsPrivacySettings)
        #expect(model.syncState == .waiting)

        let afterFiveSeconds = ContinuousClock.now + .seconds(5)
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.permissionHint?.contains("尚未采集到有声帧") == true)
        #expect(model.showsPrivacySettings)

        session.captureStatus = capture(audibleFrames: 1)
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.permissionHint == nil)
        #expect(!model.showsPrivacySettings)
        #expect(model.syncState == .waiting)

        let device = try #require(model.selectedDevices.first)
        session.statuses = [route(for: device, running: true)]
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.syncState == .syncing)

        session.statuses = [route(for: device, running: false)]
        model.sampleStatus(now: afterFiveSeconds)
        #expect(model.syncState == .waiting)
    }
}

@Test @MainActor func restoresOfflineSelectionAfterReconnectWithNewID() async throws {
    try await withPreferences { _, store in
        var online = [output("speaker", id: 1), output("headset", id: 2)]
        let session = TestSession()
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        #expect(model.hardwareWarnings.isEmpty)
        model.setSelected(true, uid: "headset")
        #expect(model.hardwareWarnings["headset"] == "系统已静音")
        model.setVolume(37, uid: "headset")
        await model.start()?.value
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
        await model.start()?.value
        #expect(session.started == [1, 15])
        #expect(session.changes.contains(.volume(37, 15)))
    }
}

@Test @MainActor func appliesLiveCalibrationAndClearsRunOnFormatChange() async throws {
    try await withPreferences { _, store in
        let online = [output("speaker", id: 1), output("headset", id: 2, latency: 4_800)]
        let session = TestSession()
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "speaker")
        model.setSelected(true, uid: "headset")
        #expect(model.effectiveDelay(uid: "speaker") == 100)
        model.setDelay(.manual(0), uid: "speaker")
        #expect(model.effectiveDelay(uid: "speaker") == 100)
        await model.start()?.value

        model.setDelay(.manual(120), uid: "speaker")
        #expect(session.changes.last == .delay(120, 1))
        #expect(model.effectiveDelay(uid: "speaker") == 220)
        #expect(model.automaticDelay(uid: "speaker") == 100)
        model.setDelay(.manual(500), uid: "speaker")
        #expect(model.effectiveDelay(uid: "speaker") == 600)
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

@Test @MainActor func captureTimeoutRetriesOnlyOnce() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        let timeout = CaptureStartError(HALError(operation: "启动采集 IOProc", status: MACH_RCV_TIMED_OUT))
        session.startErrors = [timeout]
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value
        #expect(session.startAttempts == 2)
        #expect(model.isRunning)

        model.stop()
        session.startErrors = [timeout, timeout]
        await model.start()?.value
        #expect(session.startAttempts == 4)
        #expect(model.syncState == .idle)
        #expect(model.startupFailed)
        #expect(model.message?.contains("超时") == true)
    }
}

@Test @MainActor func stoppingBeforeCaptureTimeoutPreventsRetry() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        session.startErrors = [CaptureStartError(HALError(operation: "启动采集 IOProc", status: MACH_RCV_TIMED_OUT))]
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        session.onStart = { [weak model] in model?.stop() }
        await model.start()?.value

        #expect(session.startAttempts == 1)
        #expect(!model.isStarting)
        #expect(!model.isRunning)
        #expect(model.syncState == .idle)
        #expect(!model.startupFailed)
        #expect(model.message == nil)
    }
}

@Test @MainActor func startupCancellationDoesNotShowFailure() async throws {
    try await withPreferences { _, store in
        let session = TestSession()
        session.startErrors = [CancellationError()]
        session.stopIssues = ["清理失败"]
        let model = MenuModel(store: store, session: session, enumerate: { [output("headset", id: 2)] },
                              hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        await model.start()?.value

        #expect(!model.isStarting)
        #expect(model.syncState == .idle)
        #expect(!model.startupFailed)
        #expect(model.message == nil)
    }
}

@Test(arguments: [true, false]) @MainActor
func captureTimeoutRefreshesSelectedDevices(reconnected: Bool) async throws {
    try await withPreferences { _, store in
        var online = [output("headset", id: 2)]
        let session = TestSession()
        session.startErrors = [CaptureStartError(HALError(operation: "启动采集 IOProc", status: MACH_RCV_TIMED_OUT))]
        session.onStart = { online = reconnected ? [output("headset", id: 15)] : [] }
        let model = MenuModel(store: store, session: session, enumerate: { online }, hardwareStatus: hardwareStatus)
        model.refreshDevices()
        model.setSelected(true, uid: "headset")
        model.setVolume(37, uid: "headset")
        await model.start()?.value

        #expect(!model.isStarting)
        #expect(model.isSelected("headset"))
        if reconnected {
            #expect(session.startAttempts == 2)
            #expect(model.isRunning)
            #expect(session.started == [15])
            #expect(session.changes.contains(.volume(37, 15)))
            model.setMuted(true, uid: "headset")
            #expect(session.changes.last == .mute(true, 15))
        } else {
            #expect(session.startAttempts == 1)
            #expect(model.selectedDevices.isEmpty)
            #expect(!model.isRunning)
            #expect(model.syncState == .idle)
        }
    }
}

private func route(for device: OutputDevice, running: Bool) -> RouteStatus {
    RouteStatus(formats: [], buffers: PCMBufferStatus(RTBufferStats()), device: device,
                baseline: DelayBaseline.align([0])[0], delayMilliseconds: 0, automatic: true,
                volume: 100, muted: false, driftPPM: 0, correctionPPM: 0, ringFrames: 0,
                ringMilliseconds: 0, filteredRingMilliseconds: 0, targetRingMilliseconds: 0,
                underruns: 0, overflows: 0, resyncs: 0, running: running,
                outputCallbacks: 1, outputFrames: 512, outputAudibleFrames: 1, peak: 1,
                hardware: hardwareStatus(device))
}
