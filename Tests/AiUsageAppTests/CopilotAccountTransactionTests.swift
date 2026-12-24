import Foundation
import Testing
@testable import AiUsageApp

private enum CopilotAccountTestError: LocalizedError {
    case deviceCodeDenied
    case credentialRead
    case credentialWrite
    case settingsWrite
    case quotaUnavailable

    var errorDescription: String? {
        switch self {
        case .deviceCodeDenied: "Device authorization was denied."
        case .credentialRead: "Credential storage could not be accessed."
        case .credentialWrite: "Credential storage failed."
        case .settingsWrite: "Settings persistence failed."
        case .quotaUnavailable: "The Copilot quota endpoint is unavailable."
        }
    }
}

@MainActor
private final class FakeCopilotCredentialStore: CopilotCredentialStore {
    var values: [String: String]
    var failingAccounts = Set<String>()
    var failingLoadAccounts = Set<String>()
    var alwaysFailingAccounts = Set<String>()

    init(values: [String: String]) {
        self.values = values
    }

    func loadString(account: String, allowInteraction: Bool) throws -> String? {
        guard !failingLoadAccounts.contains(account) else {
            throw CopilotAccountTestError.credentialRead
        }
        return values[account]
    }

    func save(string: String, account: String, allowInteraction: Bool) throws {
        guard !alwaysFailingAccounts.contains(account) else {
            throw CopilotAccountTestError.credentialWrite
        }
        if failingAccounts.remove(account) != nil {
            throw CopilotAccountTestError.credentialWrite
        }
        values[account] = string
    }

    func delete(account: String) throws {
        values.removeValue(forKey: account)
    }
}

private actor CopilotAuthenticationStub {
    private let pollResult: CopilotPollResult
    private let pollFailure: Bool
    private let suspendRequest: Bool
    private let suspendPoll: Bool
    private var requestContinuation: CheckedContinuation<CopilotDeviceCode, any Error>?
    private var requestStarted = false
    private var requestStartWaiter: CheckedContinuation<Void, Never>?
    private var suspendedRequestHost: String?
    private var pollContinuation: CheckedContinuation<CopilotPollResult, any Error>?
    private var pollStarted = false
    private var pollStartWaiter: CheckedContinuation<Void, Never>?
    private var requestedHosts: [String] = []
    private var pollCount = 0

    init(
        pollResult: CopilotPollResult = CopilotPollResult(status: "expired", retryAfterSeconds: nil, accessToken: nil),
        pollFailure: Bool = false,
        suspendRequest: Bool = false,
        suspendPoll: Bool = false
    ) {
        self.pollResult = pollResult
        self.pollFailure = pollFailure
        self.suspendRequest = suspendRequest
        self.suspendPoll = suspendPoll
    }

    func client() -> CopilotAuthenticationClient {
        CopilotAuthenticationClient(
            requestDeviceCode: { host in try await self.requestDeviceCode(host: host) },
            pollToken: { host, deviceCode, interval in
                try await self.pollToken(host: host, deviceCode: deviceCode, interval: interval)
            }
        )
    }

    func requestDeviceCode(host: String) async throws -> CopilotDeviceCode {
        requestedHosts.append(host)
        guard suspendRequest else { return deviceCode(host: host) }
        return try await withCheckedThrowingContinuation { continuation in
            requestContinuation = continuation
            suspendedRequestHost = host
            requestStarted = true
            requestStartWaiter?.resume()
            requestStartWaiter = nil
        }
    }

    func pollToken(host: String, deviceCode: String, interval: Int) async throws -> CopilotPollResult {
        pollCount += 1
        pollStarted = true
        pollStartWaiter?.resume()
        pollStartWaiter = nil
        if suspendPoll {
            return try await withCheckedThrowingContinuation { pollContinuation = $0 }
        }
        if pollFailure {
            throw CopilotAccountTestError.deviceCodeDenied
        }
        return pollResult
    }

    func waitForRequestStart() async {
        if requestStarted { return }
        await withCheckedContinuation { requestStartWaiter = $0 }
    }

    func resumeRequest() {
        guard let continuation = requestContinuation,
              let host = suspendedRequestHost else {
            return
        }
        requestContinuation = nil
        suspendedRequestHost = nil
        continuation.resume(returning: deviceCode(host: host))
    }

    func waitForPollStart() async {
        if pollStarted { return }
        await withCheckedContinuation { pollStartWaiter = $0 }
    }

    func resumePoll() {
        guard let continuation = pollContinuation else { return }
        pollContinuation = nil
        if pollFailure {
            continuation.resume(throwing: CopilotAccountTestError.deviceCodeDenied)
        } else {
            continuation.resume(returning: pollResult)
        }
    }

    func requestedHostList() -> [String] { requestedHosts }

    func pollCountValue() -> Int { pollCount }

    private func deviceCode(host: String) -> CopilotDeviceCode {
        CopilotDeviceCode(
            deviceCode: "test-device-code",
            userCode: "TEST-CODE",
            verificationUri: "https://\(host)/login/device",
            expiresIn: 30,
            interval: 1
        )
    }
}

private actor CopilotRefreshStub {
    private var shouldSuspendNextRefresh = false
    private var pendingRefresh: CheckedContinuation<[ProviderSnapshot], any Error>?
    private var pendingHost: String?
    private var pendingToken: String?
    private var pendingDate: Date?
    private var refreshStartWaiter: CheckedContinuation<(String, String?), Never>?
    private var startedRefresh: (String, String?)?
    private var quotaFailures = Set<String>()
    private var refreshCount = 0
    private var remainingFractions: [String: Double] = ["github.com": 0.72, "my-company.ghe.com": 0.28]

    func suspendNextRefresh() {
        shouldSuspendNextRefresh = true
    }

    func failQuota(for host: String) {
        quotaFailures.insert(host)
    }

    func setRemainingFraction(_ fraction: Double, for host: String) {
        remainingFractions[host] = fraction
    }

    func refresh(host: String, token: String?, now: Date) async throws -> [ProviderSnapshot] {
        refreshCount += 1
        if shouldSuspendNextRefresh {
            shouldSuspendNextRefresh = false
            return try await withCheckedThrowingContinuation { continuation in
                pendingRefresh = continuation
                pendingHost = host
                pendingToken = token
                pendingDate = now
                startedRefresh = (host, token)
                refreshStartWaiter?.resume(returning: (host, token))
                refreshStartWaiter = nil
            }
        }
        return snapshots(host: host, token: token, now: now, failed: quotaFailures.contains(host))
    }

    func waitForRefreshStart() async -> (String, String?) {
        if let startedRefresh {
            self.startedRefresh = nil
            return startedRefresh
        }
        return await withCheckedContinuation { refreshStartWaiter = $0 }
    }

    func resumeRefresh() {
        guard let continuation = pendingRefresh,
              let host = pendingHost,
              let token = pendingToken,
              let now = pendingDate else {
            return
        }
        pendingRefresh = nil
        pendingHost = nil
        pendingToken = nil
        pendingDate = nil
        continuation.resume(returning: snapshots(host: host, token: token, now: now, failed: false))
    }

    func failPendingRefresh() {
        guard let continuation = pendingRefresh else { return }
        pendingRefresh = nil
        pendingHost = nil
        pendingToken = nil
        pendingDate = nil
        continuation.resume(throwing: CopilotAccountTestError.quotaUnavailable)
    }

    func refreshCountValue() -> Int { refreshCount }

    private func snapshots(host: String, token: String?, now: Date, failed: Bool) -> [ProviderSnapshot] {
        let codex = ProviderSnapshot(
            provider: .codex,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [],
            errorDescription: nil,
            sourceDescription: nil
        )
        let claude = ProviderSnapshot(
            provider: .claude,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [],
            errorDescription: nil,
            sourceDescription: nil
        )
        let fraction = remainingFractions[host] ?? 0.4
        let copilot = ProviderSnapshot(
            provider: .copilot,
            authState: token == nil ? .signedOut : .configured,
            fetchState: token == nil ? .missingAuth : (failed ? .failed : .ok),
            fetchedAtUTC: token == nil ? nil : now,
            metrics: [UsageMetric(
                kind: .copilotMonthly,
                remainingFraction: failed || token == nil ? nil : fraction,
                remainingValue: failed || token == nil ? nil : fraction * 100,
                totalValue: failed || token == nil ? nil : 100,
                unit: .credits,
                resetAtUTC: nil,
                lastUpdatedAtUTC: now,
                detailText: nil
            )],
            errorDescription: failed ? CopilotAccountTestError.quotaUnavailable.localizedDescription : nil,
            sourceDescription: host
        )
        return [codex, claude, copilot]
    }
}

private actor CopilotCommitGate {
    private var isEntered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pauseBeforeCommit() async {
        isEntered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if isEntered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@MainActor
private struct CopilotAccountFixture {
    let environment: AppEnvironment
    let settings: SettingsStore
    let usageStore: UsageStore
    let credentials: FakeCopilotCredentialStore
    let refresh: CopilotRefreshStub
    let defaults: UserDefaults
    let defaultsSuiteName: String
}

@MainActor
private func makeCopilotAccountFixture(
    auth: CopilotAuthenticationStub,
    refresh: CopilotRefreshStub,
    activeHost: CopilotHost = .github,
    activeToken: String? = "github-old-token",
    targetHost: String? = nil,
    targetToken: String? = nil,
    failingSettingsHost: String? = nil,
    failingCredentialLoads: Bool = false,
    beforeCopilotAccountCommit: @escaping @MainActor () async -> Void = {},
    afterCopilotAccountCommit: @escaping @MainActor () async -> Void = {}
) -> CopilotAccountFixture {
    let defaultsSuiteName = "CopilotAccountTransactionTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: defaultsSuiteName)!
    defaults.set(activeHost.host, forKey: "copilotHost")
    var preferences = DisplayPreferences.default
    preferences.showAheadNotifications = false
    preferences.showBehindNotifications = false
    preferences.showCodexResetNotifications = false
    preferences.showClaudeResetNotifications = false
    preferences.showCodexScheduledResetNotifications = false
    preferences.showClaudeScheduledResetNotifications = false
    defaults.set(try? JSONEncoder().encode(preferences), forKey: "displayPreferences")

    let settings = SettingsStore(defaults: defaults, persistCopilotHost: { host in
        if host == failingSettingsHost {
            throw CopilotAccountTestError.settingsWrite
        }
        defaults.set(host, forKey: "copilotHost")
    })
    var credentialValues: [String: String] = [:]
    if let activeToken {
        credentialValues[activeHost.tokenAccount] = activeToken
    }
    if let targetHost, let targetToken {
        credentialValues[CopilotHost(input: targetHost)!.tokenAccount] = targetToken
    }
    let credentials = FakeCopilotCredentialStore(values: credentialValues)
    if failingCredentialLoads {
        credentials.failingLoadAccounts.insert(activeHost.tokenAccount)
    }
    let usageStore = UsageStore(defaults: defaults)
    let now = Date(timeIntervalSince1970: 1_776_056_400)
    let initialSnapshots = snapshotsForTest(host: activeHost.host, token: activeToken, now: now)
    usageStore.saveSnapshots(
        Dictionary(uniqueKeysWithValues: initialSnapshots.map { ($0.provider, $0) }),
        copilotIdentity: CopilotSnapshotIdentity.make(host: activeHost, token: activeToken)
    )
    usageStore.saveAlertStates([
        "copilotMonthly-ahead": UsageAlertState(
            direction: .ahead,
            metricKind: .copilotMonthly,
            lastTriggeredAtUTC: now,
            lastExtremeDelta: -0.2,
            isArmed: false
        ),
        "codexWeekly-ahead": UsageAlertState(
            direction: .ahead,
            metricKind: .codexWeekly,
            lastTriggeredAtUTC: now,
            lastExtremeDelta: -0.1,
            isArmed: true
        ),
    ])

    let environment = makeCopilotAppEnvironment(
        settings: settings,
        usageStore: usageStore,
        credentials: credentials,
        defaults: defaults,
        auth: auth,
        refresh: refresh,
        beforeCopilotAccountCommit: beforeCopilotAccountCommit,
        afterCopilotAccountCommit: afterCopilotAccountCommit
    )
    return CopilotAccountFixture(
        environment: environment,
        settings: settings,
        usageStore: usageStore,
        credentials: credentials,
        refresh: refresh,
        defaults: defaults,
        defaultsSuiteName: defaultsSuiteName
    )
}

@MainActor
private func makeCopilotAppEnvironment(
    settings: SettingsStore,
    usageStore: UsageStore,
    credentials: FakeCopilotCredentialStore,
    defaults: UserDefaults,
    auth: CopilotAuthenticationStub,
    refresh: CopilotRefreshStub,
    beforeCopilotAccountCommit: @escaping @MainActor () async -> Void = {},
    afterCopilotAccountCommit: @escaping @MainActor () async -> Void = {}
) -> AppEnvironment {
    AppEnvironment(
        settings: settings,
        keychain: KeychainStore(service: "CopilotAccountTransactionTests.\(UUID().uuidString)"),
        claudeCredentials: ClaudeOAuthCredentialsStore(rawDataLoader: { throw ClaudeOAuthCredentialsError.notFound }),
        claudeSession: ClaudeSessionStore(load: { nil }, save: { _ in }),
        usageStore: usageStore,
        logStore: LogStore(defaults: defaults),
        claudeRecoveryClient: ClaudeRecoveryClient(signIn: { _ in throw CopilotAccountTestError.deviceCodeDenied }),
        copilotCredentials: credentials,
        copilotAuthenticationClient: CopilotAuthenticationClient(
            requestDeviceCode: { host in try await auth.requestDeviceCode(host: host) },
            pollToken: { host, deviceCode, interval in try await auth.pollToken(host: host, deviceCode: deviceCode, interval: interval) }
        ),
        refreshAllProviders: { host, token, _, now in try await refresh.refresh(host: host, token: token, now: now) },
        openVerificationURL: { _ in },
        beforeCopilotAccountCommit: beforeCopilotAccountCommit,
        afterCopilotAccountCommit: afterCopilotAccountCommit
    )
}

private func snapshotsForTest(host: String, token: String?, now: Date) -> [ProviderSnapshot] {
    let quota = UsageMetric(
        kind: .copilotMonthly,
        remainingFraction: token == nil ? nil : 0.72,
        remainingValue: token == nil ? nil : 72,
        totalValue: token == nil ? nil : 100,
        unit: .credits,
        resetAtUTC: nil,
        lastUpdatedAtUTC: now,
        detailText: nil
    )
    return [
        ProviderSnapshot(provider: .codex, authState: .signedOut, fetchState: .missingAuth, fetchedAtUTC: nil, metrics: [], errorDescription: nil, sourceDescription: nil),
        ProviderSnapshot(provider: .claude, authState: .signedOut, fetchState: .missingAuth, fetchedAtUTC: nil, metrics: [], errorDescription: nil, sourceDescription: nil),
        ProviderSnapshot(
            provider: .copilot,
            authState: token == nil ? .signedOut : .authenticated,
            fetchState: token == nil ? .missingAuth : .ok,
            fetchedAtUTC: token == nil ? nil : now,
            metrics: [quota],
            errorDescription: nil,
            sourceDescription: host
        ),
    ]
}

@Suite("CopilotAccountTransactionTests", .serialized)
struct CopilotAccountTransactionTests {
    @Test
    @MainActor
    func refreshWhileKeychainIsUnavailablePreservesSnapshotForNextLaunch() async {
        let auth = CopilotAuthenticationStub()
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            failingCredentialLoads: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldAlerts = fixture.usageStore.loadAlertStates()
        #expect(fixture.environment.snapshot(for: .copilot) == nil)

        await fixture.environment.refreshNow()

        #expect(fixture.environment.snapshot(for: .copilot) == nil)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        fixture.credentials.failingLoadAccounts.remove(CopilotHost.github.tokenAccount)
        await fixture.environment.refreshNow()
        #expect(fixture.environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == 0.72)
        let reopenedStore = UsageStore(defaults: fixture.defaults)
        let reopened = makeCopilotAppEnvironment(
            settings: SettingsStore(defaults: fixture.defaults),
            usageStore: reopenedStore,
            credentials: fixture.credentials,
            defaults: fixture.defaults,
            auth: auth,
            refresh: refresh
        )

        #expect(reopened.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == 0.72)
    }

    @Test
    @MainActor
    func deniedOAuthAttemptPreservesActiveHostQuotaAlertsAndTargetCredential() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(pollFailure: true)
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "inactive-enterprise-token"
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()

        await fixture.environment.signInToCopilot(host: target)

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "inactive-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        #expect(fixture.environment.copilotSignInPhase == .idle)
        #expect(fixture.environment.copilotSignInStatusMessage == CopilotAccountTestError.deviceCodeDenied.localizedDescription)
        let requestedHosts = await auth.requestedHostList()
        #expect(requestedHosts == [target.host])
    }

    @Test
    @MainActor
    func cancellationDuringDeviceCodeRequestLeavesActiveAccountUntouched() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(suspendRequest: true)
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "inactive-enterprise-token"
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForRequestStart()

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        fixture.environment.cancelCopilotSignIn()
        await auth.resumeRequest()
        await signIn.value

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "inactive-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        #expect(fixture.environment.copilotSignInPhase == .idle)
    }

    @Test
    @MainActor
    func cancellationAfterOAuthTokenButBeforeAccountCommitCannotActivateCandidate() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let gate = CopilotCommitGate()
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "candidate-enterprise-token")
        )
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "previous-enterprise-token",
            beforeCopilotAccountCommit: { await gate.pauseBeforeCommit() }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let previousSnapshot = fixture.environment.snapshot(for: .copilot)
        let previousAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await gate.waitUntilEntered()

        fixture.environment.cancelCopilotSignIn()
        await gate.release()
        await signIn.value

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "previous-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot) == previousSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == previousAlerts)
        #expect(fixture.environment.copilotSignInPhase == .idle)
    }

    @Test
    @MainActor
    func credentialWriteFailureOnSameHostPreservesTokenQuotaAndAlerts() async {
        let auth = CopilotAuthenticationStub(pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "new-github-token"))
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(auth: auth, refresh: refresh, activeToken: "github-old-token")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        fixture.credentials.failingAccounts.insert(CopilotHost.github.tokenAccount)
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()

        await fixture.environment.signInToCopilot(host: .github)

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        #expect(fixture.environment.copilotSignInPhase == .idle)
        #expect(fixture.environment.copilotSignInStatusMessage == CopilotAccountTestError.credentialWrite.localizedDescription)
    }

    @Test
    @MainActor
    func failedCredentialRollbackFailsClosedAndDoesNotKeepOldQuotaVisible() async {
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "candidate-github-token")
        )
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(auth: auth, refresh: refresh)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        fixture.credentials.alwaysFailingAccounts.insert(CopilotHost.github.tokenAccount)

        await fixture.environment.signInToCopilot(host: .github)

        let rollbackMessage = Localizer(language: .englishUS).text(.copilotAccountRollbackFailed)
        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.environment.snapshot(for: .copilot)?.fetchState == .failed)
        #expect(fixture.environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == nil)
        #expect(fixture.environment.snapshot(for: .copilot)?.errorDescription == rollbackMessage)
        #expect(fixture.environment.copilotSignInStatusMessage == rollbackMessage)
    }

    @Test
    @MainActor
    func settingsWriteFailureRestoresCandidateCredentialAndActiveData() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "new-enterprise-token"))
        let refresh = CopilotRefreshStub()
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "old-inactive-enterprise-token",
            failingSettingsHost: target.host
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()

        await fixture.environment.signInToCopilot(host: target)

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "old-inactive-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        #expect(fixture.environment.copilotSignInStatusMessage == CopilotAccountTestError.settingsWrite.localizedDescription)
        let refreshCount = await fixture.refresh.refreshCountValue()
        #expect(refreshCount == 0)
        let reloaded = SettingsStore(defaults: fixture.defaults)
        #expect(reloaded.copilotHost == .github)
    }

    @Test
    @MainActor
    func newGheAccountCommitsOnlyAfterOAuthAndShowsQuotaFailure() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "new-enterprise-token"),
            suspendPoll: true
        )
        let refresh = CopilotRefreshStub()
        await refresh.failQuota(for: target.host)
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "old-inactive-enterprise-token"
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForPollStart()

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "old-inactive-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        let pollCount = await auth.pollCountValue()
        #expect(pollCount == 1)

        await auth.resumePoll()
        await signIn.value

        #expect(fixture.settings.copilotHost == target)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "new-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot)?.fetchState == .failed)
        #expect(fixture.environment.snapshot(for: .copilot)?.errorDescription == CopilotAccountTestError.quotaUnavailable.localizedDescription)
        #expect(Set(fixture.usageStore.loadAlertStates().keys) == Set(["codexWeekly-ahead"]))
        #expect(fixture.environment.copilotSignInPhase == .idle)
    }

    @Test
    @MainActor
    func sameHostAuthenticationDoesNotReplaceQuotaUntilOAuthSucceeds() async {
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "new-github-token"),
            suspendPoll: true
        )
        let refresh = CopilotRefreshStub()
        await refresh.failQuota(for: CopilotHost.github.host)
        let fixture = makeCopilotAccountFixture(auth: auth, refresh: refresh, activeToken: "github-old-token")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: .github) }
        await auth.waitForPollStart()

        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        await auth.resumePoll()
        await signIn.value

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "new-github-token")
        #expect(fixture.environment.snapshot(for: .copilot)?.fetchState == .failed)
        #expect(Set(fixture.usageStore.loadAlertStates().keys) == Set(["codexWeekly-ahead"]))
        #expect(fixture.environment.copilotSignInStatusMessage == Localizer(language: .englishUS).text(.copilotQuotaRefreshFailed))
    }

    @Test
    @MainActor
    func failedCopilotSnapshotResponseDuringOAuthIsDiscardedWhenAttemptIsCanceled() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "candidate-enterprise-token"),
            suspendPoll: true
        )
        let refresh = CopilotRefreshStub()
        await refresh.failQuota(for: CopilotHost.github.host)
        let fixture = makeCopilotAccountFixture(auth: auth, refresh: refresh)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForPollStart()

        await fixture.environment.refreshNow()
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)

        fixture.environment.cancelCopilotSignIn()
        await auth.resumePoll()
        await signIn.value

        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
    }

    @Test
    @MainActor
    func failedRefreshStartedDuringOAuthAndCompletedAfterCancellationPreservesCopilotSnapshotAndAlerts() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "candidate-enterprise-token"),
            suspendPoll: true
        )
        let refresh = CopilotRefreshStub()
        await refresh.suspendNextRefresh()
        let fixture = makeCopilotAccountFixture(auth: auth, refresh: refresh)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let oldSnapshot = fixture.environment.snapshot(for: .copilot)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForPollStart()
        let refreshTask = Task { await fixture.environment.refreshNow(waitForExisting: true) }
        let startedRefresh = await refresh.waitForRefreshStart()
        #expect(startedRefresh.0 == CopilotHost.github.host)

        fixture.environment.cancelCopilotSignIn()
        await auth.resumePoll()
        await signIn.value
        await refresh.failPendingRefresh()
        await refreshTask.value

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == nil)
        #expect(fixture.environment.snapshot(for: .copilot) == oldSnapshot)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
    }

    @Test
    @MainActor
    func inFlightOldAccountRefreshCannotOverwriteCommittedCandidateSnapshot() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let gate = CopilotCommitGate()
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "complete", retryAfterSeconds: nil, accessToken: "candidate-enterprise-token")
        )
        let refresh = CopilotRefreshStub()
        await refresh.suspendNextRefresh()
        await refresh.setRemainingFraction(0.55, for: CopilotHost.github.host)
        await refresh.setRemainingFraction(0.28, for: target.host)
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "inactive-enterprise-token",
            afterCopilotAccountCommit: { await gate.pauseBeforeCommit() }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let refreshTask = Task { await fixture.environment.refreshNow(waitForExisting: true) }
        let startedRefresh = await refresh.waitForRefreshStart()
        #expect(startedRefresh.0 == CopilotHost.github.host)

        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForPollStart()
        await auth.resumePoll()
        await gate.waitUntilEntered()
        #expect(fixture.settings.copilotHost == target)
        #expect(fixture.environment.snapshot(for: .copilot)?.fetchState == .missingAuth)

        await refresh.resumeRefresh()
        await refreshTask.value
        #expect(fixture.environment.snapshot(for: .copilot)?.sourceDescription != CopilotHost.github.host)

        await gate.release()
        await signIn.value

        #expect(fixture.settings.copilotHost == target)
        #expect(fixture.credentials.values[target.tokenAccount] == "candidate-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot)?.sourceDescription == target.host)
        #expect(fixture.environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == 0.28)
    }

    @Test
    @MainActor
    func activeRefreshDuringOAuthRemainsValidWhenTheAttemptFails() async {
        let target = CopilotHost(input: "my-company.ghe.com")!
        let auth = CopilotAuthenticationStub(
            pollResult: CopilotPollResult(status: "expired", retryAfterSeconds: nil, accessToken: nil),
            suspendPoll: true
        )
        let refresh = CopilotRefreshStub()
        await refresh.suspendNextRefresh()
        await refresh.setRemainingFraction(0.55, for: CopilotHost.github.host)
        let fixture = makeCopilotAccountFixture(
            auth: auth,
            refresh: refresh,
            targetHost: target.host,
            targetToken: "inactive-enterprise-token"
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuiteName) }
        let refreshTask = Task { await fixture.environment.refreshNow(waitForExisting: true) }
        let startedRefresh = await refresh.waitForRefreshStart()
        #expect(startedRefresh.0 == CopilotHost.github.host)
        let signIn = Task { await fixture.environment.signInToCopilot(host: target) }
        await auth.waitForPollStart()

        await refresh.resumeRefresh()
        await refreshTask.value
        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == 0.55)
        let oldAlerts = fixture.usageStore.loadAlertStates()
        #expect(oldAlerts["copilotMonthly-ahead"] != nil)

        await auth.resumePoll()
        await signIn.value

        #expect(fixture.settings.copilotHost == .github)
        #expect(fixture.credentials.values[CopilotHost.github.tokenAccount] == "github-old-token")
        #expect(fixture.credentials.values[target.tokenAccount] == "inactive-enterprise-token")
        #expect(fixture.environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.remainingFraction == 0.55)
        #expect(fixture.usageStore.loadAlertStates() == oldAlerts)
        #expect(fixture.environment.copilotSignInPhase == .idle)
    }
}
