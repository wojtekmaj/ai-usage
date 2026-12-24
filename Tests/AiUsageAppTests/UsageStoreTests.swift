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

    @Test
    func interruptedHostChangeHidesPreviousCopilotSnapshot() throws {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName) }
        let oldHost = CopilotHost.github
        let newHost = try #require(CopilotHost(input: "my-company.ghe.com"))
        let snapshots = snapshotsForIdentityTest(now: Date(timeIntervalSince1970: 1_776_056_400))
        let oldIdentity = CopilotSnapshotIdentity.make(host: oldHost, token: "old-github-token")
        let newIdentity = CopilotSnapshotIdentity.make(host: newHost, token: "new-enterprise-token")
        let firstLaunch = UsageStore(defaults: defaults)
        firstLaunch.saveSnapshots(snapshots, copilotIdentity: oldIdentity)
        firstLaunch.saveAlertStates([
            "copilotMonthly-ahead": UsageAlertState(
                direction: .ahead,
                metricKind: .copilotMonthly,
                lastTriggeredAtUTC: Date(timeIntervalSince1970: 1_776_056_400),
                lastExtremeDelta: -0.2,
                isArmed: false
            )
        ])

        defaults.set(newHost.host, forKey: "copilotHost")
        let restarted = UsageStore(defaults: defaults)
        let visibleSnapshots = restarted.loadSnapshots(copilotIdentity: newIdentity, identityIsKnown: true)

        #expect(defaults.string(forKey: "copilotHost") == newHost.host)
        #expect(visibleSnapshots[.copilot] == nil)
        #expect(visibleSnapshots[.codex] != nil)
        #expect(restarted.loadAlertStates().keys.contains("copilotMonthly-ahead") == false)
    }

    @Test
    func sameHostNewCopilotUserCannotSeePreviousQuotaAndCanRestoreMatchingSnapshot() throws {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName) }
        let host = CopilotHost.github
        let snapshots = snapshotsForIdentityTest(now: Date(timeIntervalSince1970: 1_776_056_400))
        let oldIdentity = CopilotSnapshotIdentity.make(host: host, token: "first-user-token")
        let newIdentity = CopilotSnapshotIdentity.make(host: host, token: "second-user-token")
        let store = UsageStore(defaults: defaults)
        store.saveSnapshots(snapshots, copilotIdentity: oldIdentity)

        let afterUserChange = UsageStore(defaults: defaults)
        #expect(afterUserChange.loadSnapshots(copilotIdentity: newIdentity, identityIsKnown: true)[.copilot] == nil)

        let afterRestore = UsageStore(defaults: defaults)
        afterRestore.saveSnapshots(snapshots, copilotIdentity: oldIdentity)
        #expect(afterRestore.loadSnapshots(copilotIdentity: oldIdentity, identityIsKnown: true)[.copilot] != nil)
    }

    @Test
    func unavailableCredentialIdentityHidesButDoesNotErasePersistedCopilotSnapshot() {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName) }
        let identity = CopilotSnapshotIdentity.make(host: .github, token: "stable-token")
        let snapshots = snapshotsForIdentityTest(now: Date(timeIntervalSince1970: 1_776_056_400))
        let store = UsageStore(defaults: defaults)
        store.saveSnapshots(snapshots, copilotIdentity: identity)
        let originalData = defaults.data(forKey: "providerSnapshots")

        let temporarilyUnavailable = UsageStore(defaults: defaults)
        #expect(temporarilyUnavailable.loadSnapshots(copilotIdentity: nil, identityIsKnown: false)[.copilot] == nil)
        #expect(defaults.data(forKey: "providerSnapshots") == originalData)

        let afterCredentialAccessReturns = UsageStore(defaults: defaults)
        #expect(afterCredentialAccessReturns.loadSnapshots(copilotIdentity: identity, identityIsKnown: true)[.copilot] != nil)
    }

    @Test
    func legacySnapshotsAreMigratedWithoutTrustingUnboundCopilotQuota() throws {
        let defaultsSuiteName = "UsageStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName) }
        let legacySnapshots = snapshotsForIdentityTest(now: Date(timeIntervalSince1970: 1_776_056_400))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        defaults.set(try encoder.encode(Array(legacySnapshots.values)), forKey: "providerSnapshots")

        let migrated = UsageStore(defaults: defaults).loadSnapshots(
            copilotIdentity: CopilotSnapshotIdentity.make(host: .github, token: "active-token"),
            identityIsKnown: true
        )

        #expect(migrated[.codex] != nil)
        #expect(migrated[.copilot] == nil)
    }
}

private func snapshotsForIdentityTest(now: Date) -> [ProviderID: ProviderSnapshot] {
    let quota = UsageMetric(
        kind: .copilotMonthly,
        remainingFraction: 0.63,
        remainingValue: 63,
        totalValue: 100,
        unit: .credits,
        resetAtUTC: nil,
        lastUpdatedAtUTC: now,
        detailText: nil
    )
    return [
        .codex: ProviderSnapshot(provider: .codex, authState: .signedOut, fetchState: .missingAuth, fetchedAtUTC: nil, metrics: [], errorDescription: nil, sourceDescription: nil),
        .claude: ProviderSnapshot(provider: .claude, authState: .signedOut, fetchState: .missingAuth, fetchedAtUTC: nil, metrics: [], errorDescription: nil, sourceDescription: nil),
        .copilot: ProviderSnapshot(provider: .copilot, authState: .authenticated, fetchState: .ok, fetchedAtUTC: now, metrics: [quota], errorDescription: nil, sourceDescription: "github.com"),
    ]
}
