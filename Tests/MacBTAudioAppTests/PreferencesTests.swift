import Foundation
import Testing
@testable import MacBTAudioApp

@MainActor
func withPreferences(_ test: (UserDefaults, PreferencesStore) throws -> Void) throws {
    let suite = "MacBTAudioAppTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try test(defaults, PreferencesStore(defaults: defaults))
}

@Test @MainActor func restoresSettingsAndSelectionsByUID() throws {
    try withPreferences { defaults, store in
        store.save(Preferences(selectedUIDs: ["headset", "speaker"], devices: [
            "headset": DevicePreferences(volume: 55, muted: true, delay: .manual(117)),
            "speaker": DevicePreferences(volume: 90, delay: .automatic),
        ]))

        let restored = PreferencesStore(defaults: defaults).load()
        #expect(restored.selectedUIDs == ["headset", "speaker"])
        #expect(restored.devices["headset"] == DevicePreferences(volume: 55, muted: true, delay: .manual(117)))
        #expect(restored.devices["speaker"]?.delay == .automatic)
    }
}

@Test @MainActor func clampsOutOfRangeSettings() throws {
    try withPreferences { _, store in
        store.save(Preferences(devices: [
            "low": DevicePreferences(volume: -42, delay: .manual(-1)),
            "high": DevicePreferences(volume: 140, delay: .manual(501)),
        ]))

        let restored = store.load()
        #expect(restored.devices["low"]?.volume == 0)
        #expect(restored.devices["low"]?.delay == .manual(0))
        #expect(restored.devices["high"]?.volume == 100)
        #expect(restored.devices["high"]?.delay == .manual(500))
    }
}
