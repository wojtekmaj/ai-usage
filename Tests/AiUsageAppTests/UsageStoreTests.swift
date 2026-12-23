import Foundation
import Testing
@testable import AiUsageApp

struct UsageStoreTests {
    @Test
    func loadResetMarkersReadsProviderAgnosticStore() {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer {
            defaults.removePersistentDomain(forName: defaultsSuiteName)
        }

        let codexMarker = "codexFiveHour-2026-04-15T12:00:00Z"
        let claudeMarker = "claudeWeekly-2026-04-16T12:00:00Z"
        let copilotMarker = "copilotMonthly-2026-05-01T00:00:00Z"
        defaults.set([codexMarker, claudeMarker, copilotMarker], forKey: "resetMarkers")

        let store = UsageStore(defaults: defaults)

        #expect(store.loadResetMarkers() == Set([codexMarker, claudeMarker, copilotMarker]))
    }

    @Test
    func clearCopilotAlertStatesKeepsOtherProviders() {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName) }
        let date = Date(timeIntervalSince1970: 1_776_056_400)
        let store = UsageStore(defaults: defaults)
        let state = UsageAlertState(
            direction: .ahead,
            metricKind: .copilotMonthly,
            lastTriggeredAtUTC: date,
            lastExtremeDelta: -0.2,
            isArmed: false
        )
        let codexState = UsageAlertState(
            direction: .ahead,
            metricKind: .codexWeekly,
            lastTriggeredAtUTC: date,
            lastExtremeDelta: -0.2,
            isArmed: false
        )
        store.saveAlertStates(["copilotMonthly-ahead": state, "codexWeekly-ahead": codexState])

        store.clearCopilotAlertStates()

        #expect(Set(store.loadAlertStates().keys) == Set(["codexWeekly-ahead"]))
    }

    @Test
    func saveResetMarkersPreservesAllProviderMarkersTogether() {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer {
            defaults.removePersistentDomain(forName: defaultsSuiteName)
        }

        let codexMarker = "codexWeekly-2026-04-20T00:00:00Z"
        let claudeMarker = "claudeFiveHour-2026-04-15T16:30:00Z"
        let store = UsageStore(defaults: defaults)

        store.saveResetMarkers([codexMarker, claudeMarker])

        #expect(store.loadResetMarkers() == Set([codexMarker, claudeMarker]))
    }
}
