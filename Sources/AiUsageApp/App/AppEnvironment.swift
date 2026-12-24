import Combine
import Foundation
import AppKit
import SwiftUI

typealias ProviderRefreshOperation = @Sendable (
    _ copilotHost: String,
    _ copilotToken: String?,
    _ claudeCredentialsJSON: String?,
    _ now: Date
) async throws -> [ProviderSnapshot]

enum MenuBarSummaryEvaluator {
    static func value(for provider: ProviderID, snapshot: ProviderSnapshot, preferences: DisplayPreferences) -> MenuBarSummaryValue {
        switch provider {
        case .codex:
            return .percentage(snapshot.metric(preferences.codexMenuBarMetric.usageMetricKind)?.remainingFraction)
        case .claude:
            return .percentage(snapshot.metric(preferences.claudeMenuBarMetric.usageMetricKind)?.remainingFraction)
        case .copilot:
            let metric = snapshot.metric(.copilotMonthly)

            switch preferences.copilotMenuBarValue {
            case .percentage:
                return .percentage(metric?.remainingFraction)
            case .remainingValue:
                return .count(metric?.remainingValue)
            case .remainingDollars:
                return .dollars(metric?.remainingDollars)
            }
        }
    }
}

@MainActor
final class AppEnvironment: ObservableObject {
    @Published private(set) var snapshots: [ProviderID: ProviderSnapshot] = [:]
    @Published private(set) var lastRefreshAtUTC: Date?
    @Published private(set) var isRefreshing = false
    @Published var lastRefreshError: String?
    @Published private(set) var claudeReconnectPhase: ClaudeReconnectPhase?
    @Published private(set) var claudeSignInError: L10nKey?
    @Published private(set) var copilotSignInPhase: CopilotSignInPhase = .idle
    @Published private(set) var copilotSignInStatusMessage: String?

    var isReconnectingClaude: Bool { claudeReconnectPhase != nil }

    private var claudeSignInTask: Task<Void, Never>?

    var settings: SettingsStore
    let keychain: KeychainStore
    let claudeCredentials: ClaudeOAuthCredentialsStore
    let claudeSession: ClaudeSessionStore
    let usageStore: UsageStore
    let notificationService: NotificationService
    let updateChecker: UpdateChecker
    let logStore: LogStore

    private let sharedCore: SharedCoreClient
    private let copilotCredentials: CopilotCredentialStore
    private let copilotAuthenticationClient: CopilotAuthenticationClient
    private let refreshAllProviders: ProviderRefreshOperation
    private let openVerificationURL: @MainActor (URL) -> Void
    private let beforeCopilotAccountCommit: @MainActor () async -> Void
    private let afterCopilotAccountCommit: @MainActor () async -> Void
    private let claudeRecoveryClient: ClaudeRecoveryClient
    private struct CopilotCredentialRead {
        let token: String?
        let identity: String?
        let identityIsKnown: Bool
    }
    private var copilotRefreshGeneration = 0
    private var copilotSignInGeneration = 0
    private var copilotSignInTask: Task<String, Error>?
    private var statusItemController: StatusItemController?
    private var settingsWindowController: SettingsWindowController?
    private var refreshLoopTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(
        settings: SettingsStore = SettingsStore(),
        keychain: KeychainStore = KeychainStore(),
        claudeCredentials: ClaudeOAuthCredentialsStore = ClaudeOAuthCredentialsStore(),
        claudeSession: ClaudeSessionStore? = nil,
        usageStore: UsageStore = UsageStore(),
        logStore: LogStore = LogStore(),
        claudeRecoveryClient: ClaudeRecoveryClient = .live,
        copilotCredentials: CopilotCredentialStore? = nil,
        copilotAuthenticationClient: CopilotAuthenticationClient = .live,
        refreshAllProviders: ProviderRefreshOperation? = nil,
        openVerificationURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        beforeCopilotAccountCommit: @escaping @MainActor () async -> Void = {},
        afterCopilotAccountCommit: @escaping @MainActor () async -> Void = {}
    ) {
        let sharedCore = SharedCoreClient()
        self.sharedCore = sharedCore
        self.copilotCredentials = copilotCredentials ?? keychain
        self.copilotAuthenticationClient = copilotAuthenticationClient
        self.openVerificationURL = openVerificationURL
        self.beforeCopilotAccountCommit = beforeCopilotAccountCommit
        self.afterCopilotAccountCommit = afterCopilotAccountCommit
        self.refreshAllProviders = refreshAllProviders ?? { host, token, claudeJSON, now in
            try await sharedCore.refresh(
                copilotHost: host,
                copilotToken: token,
                claudeCredentialsJSON: claudeJSON,
                now: now
            )
        }
        self.claudeRecoveryClient = claudeRecoveryClient
        self.settings = settings
        self.keychain = keychain
        self.claudeCredentials = claudeCredentials
        self.claudeSession = claudeSession ?? ClaudeSessionStore(keychain: keychain)
        self.usageStore = usageStore
        self.logStore = logStore
        let notificationService = NotificationService(usageStore: usageStore, logStore: logStore)
        self.notificationService = notificationService
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        self.updateChecker = UpdateChecker(currentVersion: appVersion, notificationService: notificationService)
        let initialCopilotIdentity: String?
        let canValidateCopilotIdentity: Bool
        do {
            let token = try self.copilotCredentials.loadString(
                account: settings.copilotHost.tokenAccount,
                allowInteraction: false
            )
            initialCopilotIdentity = CopilotSnapshotIdentity.make(host: settings.copilotHost, token: token)
            canValidateCopilotIdentity = true
        } catch {
            initialCopilotIdentity = nil
            canValidateCopilotIdentity = false
        }
        let persistedSnapshots = usageStore.loadSnapshots(
            copilotIdentity: initialCopilotIdentity,
            identityIsKnown: canValidateCopilotIdentity
        )
        self.snapshots = persistedSnapshots.isEmpty ? [:] : persistedSnapshots
        self.lastRefreshAtUTC = persistedSnapshots.values.compactMap(\.fetchedAtUTC).max()

        if self.snapshots.isEmpty && canValidateCopilotIdentity {
            bootstrapPlaceholderState()
        }

        observeSettings()
    }

    var localizer: Localizer {
        settings.localizer
    }

    var hasClaudeSession: Bool { (try? claudeSession.load()) != nil }

    var visibleMenuBarItems: [MenuBarSummaryItem] {
        settings.preferences.visibleProviders.compactMap { provider in
            guard let snapshot = snapshots[provider] else {
                return nil
            }

            let value = MenuBarSummaryEvaluator.value(
                for: provider,
                snapshot: snapshot,
                preferences: settings.preferences
            )
            return MenuBarSummaryItem(provider: provider, value: value)
        }
        .sorted { $0.provider.rawValue < $1.provider.rawValue }
    }

    func start() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(environment: self)
        }

        if statusItemController == nil {
            statusItemController = StatusItemController(environment: self)
        }

        logStore.append(category: "app", message: "Application started.")
        if notificationService.notificationsAreAvailable {
            notificationService.requestAuthorizationIfNeeded()
        } else {
            logStore.append(
                level: .warning,
                category: "app",
                message: "Skipping notification authorization because the process is not running from an .app bundle."
            )
        }
        scheduleRefreshLoop()
        if settings.preferences.automaticallyCheckForUpdates {
            Task { [weak self] in
                guard let self else { return }
                await self.updateChecker.checkIfDue(localizer: self.localizer)
            }
        }
    }

    func showSettings() {
        closePanel()
        settingsWindowController?.show()
    }

    func closePanel() {
        statusItemController?.closePopover()
    }

    func quitApplication() {
        logStore.append(category: "app", message: "Application terminated by user.")
        NSApp.terminate(nil)
    }

    func refreshNow(waitForExisting: Bool = false) async {
        if waitForExisting {
            while isRefreshing {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
        }
        guard isRefreshing == false else {
            return
        }

        isRefreshing = true
        var retryAfterStaleRefresh = false
        defer {
            isRefreshing = false
            if retryAfterStaleRefresh {
                Task { await self.refreshNow() }
            }
        }

        let copilotHost = settings.copilotHost
        let copilotGeneration = copilotRefreshGeneration
        let now = Date()
        logStore.append(category: "refresh", message: "Refresh started for \(ProviderID.allCases.count) providers.")
        let copilotCredential = readCopilotCredential(for: copilotHost)
        if copilotCredential.identityIsKnown, snapshots[.copilot] == nil {
            let restoredSnapshots = usageStore.loadSnapshots(
                copilotIdentity: copilotCredential.identity,
                identityIsKnown: true
            )
            if let restoredCopilotSnapshot = restoredSnapshots[.copilot] {
                snapshots[.copilot] = restoredCopilotSnapshot
                objectWillChange.send()
            }
        }
        let previousSnapshots = snapshots
        let copilotToken = copilotCredential.token
        let copilotSignInGenerationAtStart = copilotSignInGeneration
        let candidateSignInAtRefreshStart = copilotSignInPhase == .authenticating
        var updatedSnapshots: [ProviderID: ProviderSnapshot] = [:]
        var preserveCopilotSnapshot = false
        var errors: [String] = []

        var claudeAccessFailed = false
        var credentialsJSON = "{}"
        var sessionJSON: String?
        do {
            sessionJSON = try claudeSession.load()
            if sessionJSON != nil {
                credentialsJSON = "{}"
            } else if snapshots[.claude]?.fetchState != .ok || (try? claudeCredentials.load().expiresAt).map({ $0 <= now }) == true {
                credentialsJSON = try claudeCredentials.reload()
            } else {
                credentialsJSON = try claudeCredentials.rawJSONString()
            }

            if claudeSignInError == .claudeCredentialAccessRequired {
                claudeSignInError = nil
            }
        } catch ClaudeOAuthCredentialsError.keychainError {
            claudeAccessFailed = true
            claudeSignInError = .claudeCredentialAccessRequired
        } catch is KeychainError {
            claudeAccessFailed = true
            claudeSignInError = .claudeCredentialAccessRequired
        } catch {
        }

        do {
            let refreshedSnapshots = try await refreshAllProviders(
                copilotHost.host,
                copilotToken,
                credentialsJSON,
                now
            )
            guard copilotGeneration == copilotRefreshGeneration else {
                retryAfterStaleRefresh = true
                return
            }
            updatedSnapshots = Dictionary(
                uniqueKeysWithValues: refreshedSnapshots.map { ($0.provider, $0) }
            )
            if sessionJSON == nil, claudeAccessFailed == false,
               updatedSnapshots[.claude]?.requiresClaudeSignIn == true,
               claudeCredentials.reloadWithoutInteraction(),
               let credentials = try? claudeCredentials.rawJSONString(),
               let recovered = try? await sharedCore.refreshClaude(claudeCredentialsJSON: credentials, now: now) {
                updatedSnapshots[.claude] = recovered
            }
            logStore.append(category: "shared-core", message: "Refreshed all providers through one shared-core request.")
        } catch {
            guard copilotGeneration == copilotRefreshGeneration else {
                retryAfterStaleRefresh = true
                return
            }
            logStore.append(
                level: .error,
                category: "shared-core",
                message: "Shared core refresh failed: \(error.localizedDescription)"
            )
            for provider in ProviderID.allCases {
                updatedSnapshots[provider] = failedCoreSnapshot(
                    for: provider,
                    previousSnapshot: previousSnapshots[provider],
                    error: error,
                    now: now
                )
            }
        }

        if let sessionJSON {
            do {
                updatedSnapshots[.claude] = try await refreshClaudeSession(sessionJSON, now: now)
            } catch {
                updatedSnapshots[.claude] = failedCoreSnapshot(for: .claude, previousSnapshot: nil, error: error, now: now)
            }
        }

        if claudeAccessFailed {
            updatedSnapshots[.claude]?.authState = .configured
            updatedSnapshots[.claude]?.fetchState = .failed
            updatedSnapshots[.claude]?.errorDescription = localizer.text(.claudeCredentialAccessRequired)
        }

        let candidateSignInOverlappedRefresh = candidateSignInAtRefreshStart
            || copilotSignInPhase == .authenticating
            || copilotSignInGeneration != copilotSignInGenerationAtStart
        preserveCopilotSnapshot = copilotCredential.identityIsKnown == false
            || (candidateSignInOverlappedRefresh && updatedSnapshots[.copilot]?.fetchState != .ok)
        if preserveCopilotSnapshot {
            updatedSnapshots[.copilot] = previousSnapshots[.copilot]
        }

        if updatedSnapshots[.claude]?.fetchState == .ok {
            claudeSignInError = nil
        }

        for provider in ProviderID.allCases {
            guard let snapshot = updatedSnapshots[provider] else {
                continue
            }
            logStore.append(
                level: snapshot.fetchState == .failed ? .error : .info,
                category: "refresh",
                message: "\(snapshot.provider.rawValue) -> \(snapshot.fetchState.rawValue), auth=\(snapshot.authState.rawValue), metrics=\(snapshot.metrics.count)"
            )

            if let errorDescription = snapshot.errorDescription, snapshot.fetchState == .failed {
                errors.append("\(snapshot.provider.rawValue.capitalized): \(errorDescription)")
            }
        }

        guard copilotGeneration == copilotRefreshGeneration else {
            retryAfterStaleRefresh = true
            return
        }
        snapshots = updatedSnapshots
        lastRefreshAtUTC = now
        lastRefreshError = errors.isEmpty ? nil : errors.joined(separator: "\n")
        if let lastRefreshError {
            logStore.append(level: .error, category: "refresh", message: "Refresh completed with errors: \(lastRefreshError)")
        } else {
            logStore.append(category: "refresh", message: "Refresh completed successfully.")
        }

        usageStore.saveSnapshots(
            updatedSnapshots,
            copilotIdentity: copilotCredential.identity,
            identityIsKnown: copilotCredential.identityIsKnown
        )
        var notificationSnapshots = updatedSnapshots
        if preserveCopilotSnapshot {
            notificationSnapshots.removeValue(forKey: .copilot)
        }
        await notificationService.processRefresh(
            previousSnapshots: previousSnapshots,
            newSnapshots: notificationSnapshots,
            preferences: settings.preferences,
            now: now,
            isCurrent: { copilotGeneration == copilotRefreshGeneration }
        )
        if copilotGeneration != copilotRefreshGeneration {
            retryAfterStaleRefresh = true
        }
    }

    func snapshot(for provider: ProviderID) -> ProviderSnapshot? {
        snapshots[provider]
    }

    func copilotCredentialAvailability() -> CopilotCredentialAvailability {
        let credential = readCopilotCredential(for: settings.copilotHost, allowInteraction: false)
        guard credential.identityIsKnown else { return .unavailable }
        return credential.token?.isEmpty == false ? .available : .missing
    }

    func currentAuthState(for provider: ProviderID) -> ProviderAuthState {
        switch provider {
        case .codex:
            return ((try? CodexOAuthCredentialsStore.load()) != nil) ? .configured : .signedOut
        case .claude:
            return snapshots[.claude]?.authState ?? .signedOut
        case .copilot:
            return (copilotAccessToken(for: settings.copilotHost)?.isEmpty == false) ? .configured : .signedOut
        }
    }

    @discardableResult
    func reconnectClaude() -> Task<Void, Never>? {
        guard isReconnectingClaude == false else {
            return nil
        }

        claudeReconnectPhase = .signingIn
        claudeSignInError = nil
        claudeSignInTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.claudeReconnectPhase = nil
                self.claudeSignInTask = nil
            }

            do {
                let credentials = try await self.claudeRecoveryClient.signIn(self.localizer.text(.claudeSignInCallbackMessage))
                try Task.checkCancellation()
                let snapshot = try await self.refreshClaudeUsage(credentials)

                self.logStore.append(category: "claude", message: "Recovery verification: \(snapshot.fetchState.rawValue), auth=\(snapshot.authState.rawValue).")
                if snapshot.requiresClaudeSignIn {
                    self.claudeSignInError = .claudeSignInFailed
                }
            } catch is CancellationError {
            } catch is KeychainError {
                self.claudeSignInError = .claudeCredentialAccessRequired
                self.logStore.append(level: .warning, category: "claude", message: "Credential access requires user approval; recovery stopped.")
            } catch ClaudeSignInError.timedOut {
                self.claudeSignInError = .claudeReconnectTimedOut
            } catch {
                self.claudeSignInError = .claudeSignInFailed
            }
        }

        return claudeSignInTask
    }

    private func refreshClaudeUsage(_ credentials: String) async throws -> ProviderSnapshot {
        while isRefreshing {
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        isRefreshing = true
        defer { isRefreshing = false }

        try claudeSession.save(credentials, allowInteraction: true)

        let snapshot = try await refreshClaudeSession(credentials, now: Date())
        try Task.checkCancellation()
        snapshots[.claude] = snapshot
        if snapshot.fetchState == .ok {
            lastRefreshAtUTC = snapshot.fetchedAtUTC
        }
        let errors = snapshots.values.compactMap { snapshot in
            snapshot.fetchState == .failed ? snapshot.errorDescription : nil
        }
        lastRefreshError = errors.isEmpty ? nil : errors.joined(separator: "\n")
        persistSnapshots(snapshots)

        return snapshot
    }

    private func refreshClaudeSession(_ credentials: String, now: Date) async throws -> ProviderSnapshot {
        let result = try await claudeRecoveryClient.refreshSession(credentials, now)
        do {
            try claudeSession.save(result.credentialsJson)
        } catch {
            logStore.append(level: .warning, category: "claude", message: "Claude session could not be saved to Keychain; retaining it in memory and retrying the save on the next refresh.")
        }

        return result.snapshot
    }

    func cancelClaudeSignIn() {
        claudeSignInTask?.cancel()
    }

    func signInToCopilot(host: CopilotHost) async {
        guard copilotSignInPhase == .idle else { return }
        let activeHostAtStart = settings.copilotHost
        let activeRefreshGeneration = copilotRefreshGeneration
        copilotSignInGeneration += 1
        copilotSignInStatusMessage = nil
        let signInGeneration = copilotSignInGeneration
        copilotSignInPhase = .authenticating

        let signIn = Task<String, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try Task.checkCancellation()
            let deviceCode = try await self.copilotAuthenticationClient.requestDeviceCode(host.host)
            try Task.checkCancellation()
            try self.requireCurrentCopilotAttempt(
                attemptGeneration: signInGeneration,
                activeHost: activeHostAtStart,
                activeRefreshGeneration: activeRefreshGeneration
            )
            guard deviceCode.verificationUri == host.verificationURL.absoluteString else {
                throw CopilotSignInError.invalidVerificationURL
            }

            self.openVerificationURL(host.verificationURL)
            self.logStore.append(category: "copilot", message: "Opened GitHub device flow verification page.")
            self.copilotSignInStatusMessage = self.localizer.formatted(
                .copilotDeviceFlowWaiting,
                deviceCode.userCode
            )

            guard deviceCode.expiresIn > 0 else { throw CopilotSignInError.expired }
            let expiresAt = Date().addingTimeInterval(TimeInterval(min(deviceCode.expiresIn, 3_600)))
            var delay = min(max(deviceCode.interval, 1), 60)
            while Date() < expiresAt {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(delay))
                let result = try await self.copilotAuthenticationClient.pollToken(
                    host.host,
                    deviceCode.deviceCode,
                    delay
                )
                try Task.checkCancellation()
                try self.requireCurrentCopilotAttempt(
                    attemptGeneration: signInGeneration,
                    activeHost: activeHostAtStart,
                    activeRefreshGeneration: activeRefreshGeneration
                )
                switch result.status {
                case "complete":
                    guard let token = result.accessToken else {
                        throw CopilotSignInError.missingAccessToken
                    }
                    return token
                case "expired":
                    throw CopilotSignInError.expired
                default:
                    delay = min(max(result.retryAfterSeconds ?? delay, 1), 60)
                }
            }
            throw CopilotSignInError.expired
        }
        copilotSignInTask = signIn
        defer {
            if CopilotSignInCompletionGuard.ownsAttempt(
                expectedGeneration: signInGeneration,
                currentGeneration: copilotSignInGeneration
            ) {
                copilotSignInTask = nil
                copilotSignInPhase = .idle
            }
        }

        var committedRefreshGeneration: Int?
        do {
            let token = try await signIn.value
            await beforeCopilotAccountCommit()
            try requireCurrentCopilotAttempt(
                attemptGeneration: signInGeneration,
                activeHost: activeHostAtStart,
                activeRefreshGeneration: activeRefreshGeneration
            )
            try commitCopilotToken(
                token,
                for: host,
                activeHost: activeHostAtStart,
                activeRefreshGeneration: activeRefreshGeneration,
                signInGeneration: signInGeneration
            )
            committedRefreshGeneration = copilotRefreshGeneration

            copilotSignInPhase = .refreshing
            copilotSignInTask = nil
            copilotSignInStatusMessage = nil
            objectWillChange.send()
            await afterCopilotAccountCommit()
            await refreshNow(waitForExisting: true)
            try requireCurrentCopilotSignIn(
                attemptGeneration: signInGeneration,
                host: host,
                refreshGeneration: committedRefreshGeneration!
            )

            if snapshots[.copilot]?.fetchState == .failed {
                copilotSignInStatusMessage = localizer.text(.copilotQuotaRefreshFailed)
            } else {
                copilotSignInStatusMessage = localizer.text(.copilotDeviceFlowConnected)
            }
        } catch {
            if error is CopilotAccountCommitRollbackError {
                let message = localizer.text(.copilotAccountRollbackFailed)
                failClosedCopilotState(message: message)
                copilotSignInStatusMessage = message
                objectWillChange.send()
                return
            }

            let attemptStillOwnsState = CopilotSignInCompletionGuard.ownsAttempt(
                expectedGeneration: signInGeneration,
                currentGeneration: copilotSignInGeneration
            )
            let activeAccountStillMatches = committedRefreshGeneration.map { generation in
                copilotRefreshGeneration == generation
                    && settings.copilotHost == host
                    && copilotAccessToken(for: host)?.isEmpty == false
            } ?? (
                copilotRefreshGeneration == activeRefreshGeneration
                    && settings.copilotHost == activeHostAtStart
            )

            guard attemptStillOwnsState && activeAccountStillMatches else { return }
            copilotSignInStatusMessage = error is CancellationError ? nil : error.localizedDescription
        }
    }

    private struct CopilotAccountCommitRollbackError: LocalizedError {
        var errorDescription: String? {
            "Copilot account activation rollback failed. The active host or credential may have changed; Copilot usage data was hidden."
        }
    }

    private func requireCurrentCopilotAttempt(
        attemptGeneration: Int,
        activeHost: CopilotHost,
        activeRefreshGeneration: Int
    ) throws {
        guard CopilotSignInCompletionGuard.ownsAttempt(
            expectedGeneration: attemptGeneration,
            currentGeneration: copilotSignInGeneration
        ), settings.copilotHost == activeHost,
           copilotRefreshGeneration == activeRefreshGeneration else {
            throw CancellationError()
        }
    }

    private func requireCurrentCopilotSignIn(
        attemptGeneration: Int,
        host: CopilotHost,
        refreshGeneration: Int
    ) throws {
        guard CopilotSignInCompletionGuard.isCurrent(
            expectedGeneration: attemptGeneration,
            currentGeneration: copilotSignInGeneration,
            expectedHost: host,
            selectedHost: settings.copilotHost,
            hasActiveToken: copilotAccessToken(for: host)?.isEmpty == false
        ), copilotRefreshGeneration == refreshGeneration else {
            throw CancellationError()
        }
    }

    func cancelCopilotSignIn() {
        guard copilotSignInPhase.canCancel else { return }
        copilotSignInGeneration += 1
        copilotSignInTask?.cancel()
        copilotSignInTask = nil
        copilotSignInPhase = .idle
        copilotSignInStatusMessage = nil
        objectWillChange.send()
    }

    private func commitCopilotToken(
        _ token: String,
        for host: CopilotHost,
        activeHost: CopilotHost,
        activeRefreshGeneration: Int,
        signInGeneration: Int
    ) throws {
        try requireCurrentCopilotAttempt(
            attemptGeneration: signInGeneration,
            activeHost: activeHost,
            activeRefreshGeneration: activeRefreshGeneration
        )
        let normalizedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedToken.isEmpty == false else {
            throw CopilotSignInError.missingAccessToken
        }
        let account = host.tokenAccount
        let previousTargetToken = try copilotCredentials.loadString(account: account)
        do {
            try copilotCredentials.save(string: normalizedToken, account: account)
        } catch {
            do {
                try restoreCopilotToken(previousTargetToken, account: account)
            } catch {
                throw CopilotAccountCommitRollbackError()
            }
            throw error
        }

        do {
            try settings.updateCopilotHost(host)
        } catch {
            do {
                try restoreCopilotToken(previousTargetToken, account: account)
            } catch {
                throw CopilotAccountCommitRollbackError()
            }
            throw error
        }

        copilotRefreshGeneration += 1
        snapshots[.copilot] = emptyCopilotSnapshot()
        lastRefreshError = nil
        usageStore.clearCopilotAlertStates()
        usageStore.saveSnapshots(
            snapshots,
            copilotIdentity: CopilotSnapshotIdentity.make(host: host, token: normalizedToken)
        )
        logStore.append(category: "copilot", message: "Copilot token saved to Keychain for \(host.host).")
    }

    private func failClosedCopilotState(message: String) {
        copilotRefreshGeneration += 1
        let host = settings.copilotHost
        let now = Date()
        let hasToken = copilotAccessToken(for: host)?.isEmpty == false
        snapshots[.copilot] = ProviderSnapshot(
            provider: .copilot,
            authState: hasToken ? .configured : .signedOut,
            fetchState: .failed,
            fetchedAtUTC: now,
            metrics: [UsageMetric(
                kind: .copilotMonthly,
                remainingFraction: nil,
                remainingValue: nil,
                totalValue: nil,
                unit: .credits,
                resetAtUTC: nil,
                lastUpdatedAtUTC: now,
                detailText: nil
            )],
            errorDescription: message,
            sourceDescription: host.host
        )
        lastRefreshError = message
        usageStore.clearCopilotAlertStates()
        persistSnapshots(snapshots)
    }

    private func restoreCopilotToken(_ token: String?, account: String) throws {
        if let token {
            try copilotCredentials.save(string: token, account: account)
        } else {
            try copilotCredentials.delete(account: account)
        }
    }

    func clearAuth(for provider: ProviderID) throws {
        switch provider {
        case .codex:
            logStore.append(category: "codex", message: "Codex auth is managed by Codex.")
        case .claude:
            logStore.append(category: "claude", message: "Claude auth is managed by the local Claude Code login.")
        case .copilot:
            copilotRefreshGeneration += 1
            copilotSignInGeneration += 1
            copilotSignInTask?.cancel()
            copilotSignInPhase = .idle
            copilotSignInStatusMessage = nil
            try copilotCredentials.delete(account: settings.copilotHost.tokenAccount)
            snapshots[.copilot] = emptyCopilotSnapshot()
            usageStore.clearCopilotAlertStates()
            logStore.append(category: "copilot", message: "Active Copilot credentials removed from Keychain.")
        }

        bootstrapMissingSnapshot(for: provider)
        persistSnapshots(snapshots)
    }

    private func persistSnapshots(_ snapshots: [ProviderID: ProviderSnapshot]) {
        let credential = readCopilotCredential(for: settings.copilotHost)
        usageStore.saveSnapshots(
            snapshots,
            copilotIdentity: credential.identity,
            identityIsKnown: credential.identityIsKnown
        )
    }

    func isStale(referenceDate: Date = Date()) -> Bool {
        guard let lastRefreshAtUTC else {
            return false
        }

        return referenceDate.timeIntervalSince(lastRefreshAtUTC) >= settings.stalenessThreshold
    }

    private func observeSettings() {
        settings.$preferences
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        settings.$copilotHost
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        settings.$preferences
            .removeDuplicates(by: { previous, current in
                current.shouldRescheduleRefresh(comparedTo: previous) == false
            })
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleRefreshLoop()
            }
            .store(in: &cancellables)
    }

    private func scheduleRefreshLoop() {
        refreshLoopTask?.cancel()

        let interval = settings.preferences.refreshIntervalMinutes

        refreshLoopTask = Task { [weak self] in
            guard let self else {
                return
            }

            await self.refreshNow()

            while Task.isCancelled == false {
                do {
                    try await Task.sleep(for: .seconds(interval * 60))
                } catch {
                    return
                }

                await self.refreshNow()
            }
        }
    }

    private func readCopilotCredential(
        for host: CopilotHost,
        allowInteraction: Bool = true
    ) -> CopilotCredentialRead {
        do {
            let token = try copilotCredentials.loadString(
                account: host.tokenAccount,
                allowInteraction: allowInteraction
            )
            return CopilotCredentialRead(
                token: token,
                identity: CopilotSnapshotIdentity.make(host: host, token: token),
                identityIsKnown: true
            )
        } catch {
            return CopilotCredentialRead(token: nil, identity: nil, identityIsKnown: false)
        }
    }

    private func copilotAccessToken(for host: CopilotHost) -> String? {
        readCopilotCredential(for: host).token
    }

    private func emptyCopilotSnapshot() -> ProviderSnapshot {
        let now = Date()
        return ProviderSnapshot(
            provider: .copilot,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [UsageMetric(kind: .copilotMonthly, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .credits, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil)],
            errorDescription: nil,
            sourceDescription: nil
        )
    }

    private func failedCoreSnapshot(
        for provider: ProviderID,
        previousSnapshot: ProviderSnapshot?,
        error: Error,
        now: Date
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            provider: provider,
            authState: currentAuthState(for: provider),
            fetchState: .failed,
            fetchedAtUTC: now,
            metrics: previousSnapshot?.metrics ?? [],
            errorDescription: error.localizedDescription,
            sourceDescription: "Shared Rust core"
        )
    }

    private func bootstrapPlaceholderState() {
        let now = Date()

        snapshots[.codex] = ProviderSnapshot(
            provider: .codex,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [
                UsageMetric(kind: .codexFiveHour, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .percentage, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
                UsageMetric(kind: .codexWeekly, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .percentage, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
                UsageMetric(kind: .codexCredits, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .credits, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
            ],
            errorDescription: nil,
            sourceDescription: nil
        )

        snapshots[.copilot] = ProviderSnapshot(
            provider: .copilot,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [
                UsageMetric(kind: .copilotMonthly, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .credits, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
            ],
            errorDescription: nil,
            sourceDescription: nil
        )

        snapshots[.claude] = ProviderSnapshot(
            provider: .claude,
            authState: .signedOut,
            fetchState: .missingAuth,
            fetchedAtUTC: nil,
            metrics: [
                UsageMetric(kind: .claudeFiveHour, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .percentage, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
                UsageMetric(kind: .claudeWeekly, remainingFraction: nil, remainingValue: nil, totalValue: nil, unit: .percentage, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: nil),
            ],
            errorDescription: nil,
            sourceDescription: nil
        )
    }

    private func bootstrapMissingSnapshot(for provider: ProviderID) {
        let now = Date()

        switch provider {
        case .codex:
            var codexMetrics = [
                UsageMetric(kind: .codexFiveHour, remainingFraction: snapshots[.codex]?.metric(.codexFiveHour)?.remainingFraction, remainingValue: snapshots[.codex]?.metric(.codexFiveHour)?.remainingValue, totalValue: snapshots[.codex]?.metric(.codexFiveHour)?.totalValue, unit: .percentage, resetAtUTC: snapshots[.codex]?.metric(.codexFiveHour)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.codex]?.metric(.codexFiveHour)?.detailText),
                UsageMetric(kind: .codexWeekly, remainingFraction: snapshots[.codex]?.metric(.codexWeekly)?.remainingFraction, remainingValue: snapshots[.codex]?.metric(.codexWeekly)?.remainingValue, totalValue: snapshots[.codex]?.metric(.codexWeekly)?.totalValue, unit: .percentage, resetAtUTC: snapshots[.codex]?.metric(.codexWeekly)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.codex]?.metric(.codexWeekly)?.detailText),
                UsageMetric(kind: .codexCredits, remainingFraction: nil, remainingValue: snapshots[.codex]?.metric(.codexCredits)?.remainingValue, totalValue: nil, unit: .credits, resetAtUTC: snapshots[.codex]?.metric(.codexCredits)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.codex]?.metric(.codexCredits)?.detailText),
            ]
            if let resetMetric = snapshots[.codex]?.metric(.codexLimitResets) {
                codexMetrics.append(
                    UsageMetric(kind: .codexLimitResets, remainingFraction: nil, remainingValue: resetMetric.remainingValue, totalValue: nil, unit: .credits, resetAtUTC: nil, lastUpdatedAtUTC: now, detailText: resetMetric.detailText)
                )
            }

            snapshots[.codex] = ProviderSnapshot(
                provider: .codex,
                authState: currentAuthState(for: .codex),
                fetchState: currentAuthState(for: .codex) == .signedOut ? .missingAuth : .failed,
                fetchedAtUTC: snapshots[.codex]?.fetchedAtUTC,
                metrics: codexMetrics,
                errorDescription: nil,
                sourceDescription: snapshots[.codex]?.sourceDescription
            )
        case .claude:
            snapshots[.claude] = ProviderSnapshot(
                provider: .claude,
                authState: currentAuthState(for: .claude),
                fetchState: currentAuthState(for: .claude) == .signedOut ? .missingAuth : .failed,
                fetchedAtUTC: snapshots[.claude]?.fetchedAtUTC,
                metrics: [
                    UsageMetric(kind: .claudeFiveHour, remainingFraction: snapshots[.claude]?.metric(.claudeFiveHour)?.remainingFraction, remainingValue: snapshots[.claude]?.metric(.claudeFiveHour)?.remainingValue, totalValue: snapshots[.claude]?.metric(.claudeFiveHour)?.totalValue, unit: .percentage, resetAtUTC: snapshots[.claude]?.metric(.claudeFiveHour)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.claude]?.metric(.claudeFiveHour)?.detailText),
                    UsageMetric(kind: .claudeWeekly, remainingFraction: snapshots[.claude]?.metric(.claudeWeekly)?.remainingFraction, remainingValue: snapshots[.claude]?.metric(.claudeWeekly)?.remainingValue, totalValue: snapshots[.claude]?.metric(.claudeWeekly)?.totalValue, unit: .percentage, resetAtUTC: snapshots[.claude]?.metric(.claudeWeekly)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.claude]?.metric(.claudeWeekly)?.detailText),
                ],
                errorDescription: nil,
                sourceDescription: snapshots[.claude]?.sourceDescription
            )
        case .copilot:
            snapshots[.copilot] = ProviderSnapshot(
                provider: .copilot,
                authState: currentAuthState(for: .copilot),
                fetchState: currentAuthState(for: .copilot) == .signedOut ? .missingAuth : .failed,
                fetchedAtUTC: snapshots[.copilot]?.fetchedAtUTC,
                metrics: [
                    UsageMetric(kind: .copilotMonthly, remainingFraction: snapshots[.copilot]?.metric(.copilotMonthly)?.remainingFraction, remainingValue: snapshots[.copilot]?.metric(.copilotMonthly)?.remainingValue, totalValue: snapshots[.copilot]?.metric(.copilotMonthly)?.totalValue, unit: snapshots[.copilot]?.metric(.copilotMonthly)?.unit ?? .credits, resetAtUTC: snapshots[.copilot]?.metric(.copilotMonthly)?.resetAtUTC, lastUpdatedAtUTC: now, detailText: snapshots[.copilot]?.metric(.copilotMonthly)?.detailText),
                ],
                errorDescription: nil,
                sourceDescription: snapshots[.copilot]?.sourceDescription
            )
        }
    }
}

private enum CopilotSignInError: LocalizedError {
    case expired
    case invalidVerificationURL
    case missingAccessToken

    var errorDescription: String? {
        switch self {
        case .expired:
            return "GitHub sign-in expired before it was completed."
        case .invalidVerificationURL:
            return "GitHub sign-in returned an invalid verification URL."
        case .missingAccessToken:
            return "GitHub sign-in completed without returning an access token."
        }
    }
}
