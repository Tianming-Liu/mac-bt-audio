import CoreAudio
import Dispatch

public final class OutputDeviceObservation {
    private static let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]
    private let listener: AudioObjectPropertyListenerBlock

    @MainActor
    public init(onChange: @escaping @MainActor @Sendable () -> Void) throws {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated { onChange() }
        }
        var registered: [AudioObjectPropertySelector] = []
        do {
            for selector in Self.selectors {
                var address = HAL.address(selector)
                try check(AudioObjectAddPropertyListenerBlock(HAL.system, &address, .main, listener),
                          "监听输出设备列表")
                registered.append(selector)
            }
        } catch {
            Self.remove(registered, listener: listener)
            throw error
        }
        self.listener = listener
    }

    deinit { Self.remove(Self.selectors, listener: listener) }

    private static func remove(_ selectors: [AudioObjectPropertySelector],
                               listener: @escaping AudioObjectPropertyListenerBlock) {
        for selector in selectors {
            var address = HAL.address(selector)
            AudioObjectRemovePropertyListenerBlock(HAL.system, &address, .main, listener)
        }
    }
}
