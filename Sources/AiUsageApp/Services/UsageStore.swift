import Foundation

final class UsageStore {
    private struct PersistedSnapshots: Codable {
        var snapshots: [ProviderSnapshot]
        var copilotIdentity: String?
    }

    private let defaults: UserDefaults
    private let snapshotsKey = "providerSnapshots"
    private let alertsKey = "usageAlertStates"
    private let resetMarkersKey = "resetMarkers"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadSnapshots(
        copilotIdentity: String? = nil,
        identityIsKnown: Bool = true
    ) -> [ProviderID: ProviderSnapshot] {
        guard let persisted = readPersistedSnapshots() else { return [:] }
        var snapshots = Dictionary(uniqueKeysWithValues: persisted.snapshots.map { ($0.provider, $0) })

        guard identityIsKnown else {
            snapshots.removeValue(forKey: .copilot)
            return snapshots
        }

        guard let copilotIdentity, persisted.identity == copilotIdentity else {
            snapshots.removeValue(forKey: .copilot)
            clearCopilotAlertStates()
            saveSnapshots(snapshots, copilotIdentity: copilotIdentity)
            return snapshots
        }

        return snapshots
    }

    func saveSnapshots(
        _ snapshots: [ProviderID: ProviderSnapshot],
        copilotIdentity: String? = nil,
        identityIsKnown: Bool = true
    ) {
        var snapshotsToSave = snapshots
        var identityToSave = copilotIdentity
        if identityIsKnown == false {
            if let persisted = readPersistedSnapshots() {
                if let previousCopilotSnapshot = persisted.snapshots.first(where: { $0.provider == .copilot }) {
                    snapshotsToSave[.copilot] = previousCopilotSnapshot
                } else {
                    snapshotsToSave.removeValue(forKey: .copilot)
                }
                identityToSave = persisted.identity
            }
        }
        let values = snapshotsToSave.values.sorted { $0.provider.rawValue < $1.provider.rawValue }
        guard let data = try? encoder.encode(PersistedSnapshots(snapshots: values, copilotIdentity: identityToSave)) else {
            return
        }

        defaults.set(data, forKey: snapshotsKey)
    }

    private func readPersistedSnapshots() -> (snapshots: [ProviderSnapshot], identity: String?)? {
        guard let data = defaults.data(forKey: snapshotsKey) else { return nil }
        if let archive = try? decoder.decode(PersistedSnapshots.self, from: data) {
            return (archive.snapshots, archive.copilotIdentity)
        }
        if let legacySnapshots = try? decoder.decode([ProviderSnapshot].self, from: data) {
            return (legacySnapshots, nil)
        }
        return nil
    }

    func loadAlertStates() -> [String: UsageAlertState] {
        guard let data = defaults.data(forKey: alertsKey),
              let states = try? decoder.decode([String: UsageAlertState].self, from: data) else {
            return [:]
        }

        return states
    }

    func saveAlertStates(_ states: [String: UsageAlertState]) {
        guard let data = try? encoder.encode(states) else {
            return
        }

        defaults.set(data, forKey: alertsKey)
    }

    func clearCopilotAlertStates() {
        var states = loadAlertStates()
        states = states.filter { !$0.key.hasPrefix("copilotMonthly-") }
        saveAlertStates(states)
    }

    func loadResetMarkers() -> Set<String> {
        let stored = defaults.stringArray(forKey: resetMarkersKey) ?? []
        return Set(stored)
    }

    func saveResetMarkers(_ markers: Set<String>) {
        defaults.set(Array(markers).sorted(), forKey: resetMarkersKey)
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
