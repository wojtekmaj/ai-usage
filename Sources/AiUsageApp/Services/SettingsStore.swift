import Combine
import Foundation

@MainActor
final class SettingsStore: ObservableObject {
    @Published var preferences: DisplayPreferences {
        didSet {
            persist()
        }
    }

    @Published private(set) var copilotHost: CopilotHost

    private let defaults: UserDefaults
    private let persistCopilotHost: @MainActor (String) throws -> Void
    private let key = "displayPreferences"

    init(
        defaults: UserDefaults = .standard,
        persistCopilotHost: (@MainActor (String) throws -> Void)? = nil
    ) {
        self.defaults = defaults
        self.persistCopilotHost = persistCopilotHost ?? { host in
            defaults.set(host, forKey: "copilotHost")
        }

        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(DisplayPreferences.self, from: data) {
            self.preferences = decoded
        } else {
            self.preferences = .default
        }
        self.copilotHost = defaults.string(forKey: "copilotHost").flatMap { CopilotHost(input: $0) } ?? .github
    }

    var localizer: Localizer {
        Localizer(language: preferences.language)
    }

    func updateCopilotHost(_ host: CopilotHost) throws {
        guard host != copilotHost else { return }
        try persistCopilotHost(host.host)
        copilotHost = host
    }

    var stalenessThreshold: TimeInterval {
        max(TimeInterval(preferences.refreshIntervalMinutes * 120), 15 * 60)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(preferences) else {
            return
        }

        defaults.set(data, forKey: key)
    }
}