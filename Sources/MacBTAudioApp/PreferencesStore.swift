import Foundation
import MacBTAudioCore

enum DelayMode: Codable, Equatable {
    case automatic
    case manual(Int)

    var milliseconds: Int? {
        guard case .manual(let value) = self else { return nil }
        return min(DelayBaseline.maximumMilliseconds, max(0, value))
    }
}

struct DevicePreferences: Codable, Equatable {
    let volume: Int
    let muted: Bool
    let delay: DelayMode

    init(volume: Int = 100, muted: Bool = false, delay: DelayMode = .automatic) {
        self.volume = min(100, max(0, volume))
        self.muted = muted
        self.delay = delay.milliseconds.map(DelayMode.manual) ?? .automatic
    }
}

struct Preferences: Codable {
    var selectedUIDs: Set<String> = []
    var devices: [String: DevicePreferences] = [:]
}

struct PreferencesStore {
    private static let key = "outputPreferences"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> Preferences {
        guard let data = defaults.data(forKey: Self.key),
              var preferences = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        preferences.devices = preferences.devices.mapValues {
            DevicePreferences(volume: $0.volume, muted: $0.muted, delay: $0.delay)
        }
        return preferences
    }

    func save(_ preferences: Preferences) {
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
