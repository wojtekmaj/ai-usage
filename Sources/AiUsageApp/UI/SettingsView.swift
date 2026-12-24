import SwiftUI
import AppKit

enum SettingsTab: String, CaseIterable {
    case accounts
    case display
    case notifications
    case logs
    case about

    var titleKey: L10nKey {
        switch self {
        case .accounts: .settingsTabAccounts
        case .display: .settingsTabDisplay
        case .notifications: .settingsTabNotifications
        case .logs: .settingsTabLogs
        case .about: .settingsTabAbout
        }
    }

    var symbol: String {
        switch self {
        case .accounts: "person"
        case .display: "paintpalette"
        case .notifications: "bell.badge"
        case .logs: "doc.text.magnifyingglass"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    private let cardContentInset: CGFloat = 10
    private let projectURL = URL(string: "https://github.com/wojtekmaj/ai-usage")!
    private let sponsorURL = URL(string: "https://github.com/wojtekmaj/ai-usage?sponsor=1")!
    private let reportIssueURL = URL(string: "https://github.com/wojtekmaj/ai-usage/issues/new")!

    let tab: SettingsTab

    @ObservedObject var environment: AppEnvironment
    @ObservedObject private var logStore: LogStore
    @ObservedObject private var updateChecker: UpdateChecker
    @State private var gheHostInput = ""
    @State private var gheSectionExpanded = false
    @State private var statusMessage: String?

    private var appVersion: String { updateChecker.currentVersion }

    private var footerMessage: String? {
        guard tab == .accounts else { return nil }
        if environment.copilotSignInPhase == .refreshing {
            return environment.localizer.text(.copilotRefreshingUsage)
        }
        return statusMessage ?? environment.copilotSignInStatusMessage
    }

    init(environment: AppEnvironment, tab: SettingsTab) {
        self.tab = tab
        self.environment = environment
        self._logStore = ObservedObject(wrappedValue: environment.logStore)
        self._updateChecker = ObservedObject(wrappedValue: environment.updateChecker)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .accounts: accountsTab
                case .display: displayTab
                case .notifications: notificationsTab
                case .logs: logsTab
                case .about: aboutTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if let statusMessage = footerMessage, statusMessage.isEmpty == false {
                Divider()
                HStack {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .frame(minWidth: 640, minHeight: 500)
        .onChange(of: tab) { _, _ in statusMessage = nil }
    }

    private var accountsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                providerAccountGroup(provider: .claude) {
                    if environment.currentAuthState(for: .claude) == .signedOut || environment.isReconnectingClaude || environment.claudeSignInError != nil {
                        ClaudeConnectionView(environment: environment)
                    } else {
                        Text(environment.localizer.text(environment.hasClaudeSession ? .claudeConnectedHelp : .claudeCliConnected))
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if environment.hasClaudeSession == false {
                            Button(environment.localizer.text(.reconnectClaude)) {
                                environment.reconnectClaude()
                            }
                        }
                    }
                }

                providerAccountGroup(provider: .codex) {
                    if environment.currentAuthState(for: .codex) == .signedOut {
                        Text(environment.localizer.text(.codexSessionHelp))
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Button(environment.localizer.text(.refreshNow)) {
                            Task {
                                await environment.refreshNow()
                            }
                        }
                    } else {
                        Text(environment.localizer.text(.codexCliConnected))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                providerAccountGroup(provider: .copilot) {
                    let credentialAvailability = environment.copilotCredentialAvailability()
                    let activeHost = environment.settings.copilotHost
                    let copilotSnapshot = environment.snapshot(for: .copilot)
                    let quotaRefreshFailed = copilotSnapshot?.fetchState == .failed
                    let rollbackFailed = copilotSnapshot?.errorDescription == environment.localizer.text(.copilotAccountRollbackFailed)

                    if credentialAvailability == .available {
                        Text(environment.localizer.text(
                            environment.copilotSignInPhase == .refreshing
                                ? .copilotRefreshingUsage
                                : rollbackFailed
                                    ? .copilotAccountRollbackFailed
                                    : quotaRefreshFailed
                                        ? .copilotQuotaRefreshFailed
                                        : .copilotDeviceFlowConnected
                        ))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(quotaRefreshFailed ? Color.red : Color.primary)

                        if activeHost.isGitHub == false {
                            Text(environment.localizer.formatted(.copilotActiveHostFormat, activeHost.host))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        Button(environment.localizer.text(.signOut)) {
                            do {
                                try environment.clearAuth(for: .copilot)
                                statusMessage = nil
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    } else if credentialAvailability == .unavailable {
                        Text(environment.localizer.text(.copilotCredentialUnavailable))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.red)
                        if activeHost.isGitHub == false {
                            Text(environment.localizer.formatted(.copilotActiveHostFormat, activeHost.host))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button(environment.localizer.text(.signOut)) {
                            do {
                                try environment.clearAuth(for: .copilot)
                                statusMessage = nil
                            } catch {
                                statusMessage = error.localizedDescription
                            }
                        }
                    } else {
                        Button(environment.localizer.text(.signInToGitHubCopilot)) {
                            beginCopilotSignIn(to: .github)
                        }
                        .disabled(environment.copilotSignInPhase != .idle)

                        if environment.copilotSignInPhase.canCancel {
                            Button(environment.localizer.text(.cancelCopilotSignIn)) {
                                environment.cancelCopilotSignIn()
                            }
                        }

                        DisclosureGroup(isExpanded: $gheSectionExpanded) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(environment.localizer.text(.copilotEnterpriseNotice))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)

                                TextField(environment.localizer.text(.copilotGheHostPlaceholder), text: $gheHostInput)
                                    .textFieldStyle(.roundedBorder)
                                    .onAppear {
                                        if activeHost.isGitHub == false {
                                            gheHostInput = activeHost.host
                                        }
                                    }
                                Button(environment.localizer.text(.signInToGitHubEnterprise)) {
                                    guard let host = CopilotHost(input: gheHostInput), host.isGitHub == false else {
                                        statusMessage = environment.localizer.text(.copilotGheHostInvalid)
                                        return
                                    }
                                    beginCopilotSignIn(to: host)
                                }
                                .disabled(environment.copilotSignInPhase != .idle)
                            }
                            .padding(.top, 6)
                        } label: {
                            Text(environment.localizer.text(.copilotGheSectionTitle))
                                .font(.body.weight(.medium))
                        }
                    }
                }
                .onChange(of: environment.copilotCredentialAvailability()) { _, _ in
                    gheSectionExpanded = false
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var displayTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                settingsSection(title: environment.localizer.text(.generalSection)) {
                    settingsCard {
                        settingsRow(title: environment.localizer.text(.language)) {
                            Picker(environment.localizer.text(.language), selection: $environment.settings.preferences.language) {
                                ForEach(AppLanguage.allCases) { language in
                                    Text(language.displayName).tag(language)
                                }
                            }
                            .pickerStyle(.menu)
                            .controlSize(.regular)
                        }

                        settingsDivider()

                        settingsRow(title: environment.localizer.text(.refreshInterval)) {
                            Picker(environment.localizer.text(.refreshInterval), selection: $environment.settings.preferences.refreshIntervalMinutes) {
                                Text("1 min").tag(1)
                                Text("5 min").tag(5)
                                Text("10 min").tag(10)
                                Text("15 min").tag(15)
                            }
                            .pickerStyle(.menu)
                            .controlSize(.regular)
                        }
                    }
                }

                settingsSection(title: environment.localizer.text(.appearanceSection)) {
                    settingsCard {
                        settingsRow(title: environment.localizer.text(.usagePanelBackground)) {
                            Picker(environment.localizer.text(.usagePanelBackground), selection: $environment.settings.preferences.usagePanelBackgroundStyle) {
                                Text(environment.localizer.text(.usagePanelBackgroundRegularMaterial)).tag(UsagePanelBackgroundStyle.regularMaterial)
                                Text(environment.localizer.text(.usagePanelBackgroundSolidAdaptive)).tag(UsagePanelBackgroundStyle.solidAdaptive)
                            }
                            .pickerStyle(.menu)
                            .controlSize(.regular)
                        }

                        settingsDivider()

                        settingsRow(title: environment.localizer.text(.usageBarColors)) {
                            Picker(environment.localizer.text(.usageBarColors), selection: $environment.settings.preferences.usageBarColorStyle) {
                                Text(environment.localizer.text(.usageBarColorsDefault)).tag(UsageBarColorStyle.defaultColors)
                                Text(environment.localizer.text(.usageBarColorsSystemAccent)).tag(UsageBarColorStyle.systemAccent)
                            }
                            .pickerStyle(.menu)
                            .controlSize(.regular)
                        }
                    }
                }

                settingsSection(title: environment.localizer.text(.menuBarSection)) {
                    VStack(alignment: .leading, spacing: 16) {
                        menuBarProviderCard(provider: .claude)
                        menuBarProviderCard(provider: .codex)
                        menuBarProviderCard(provider: .copilot)
                    }
                }

                settingsSection(title: environment.localizer.text(.mainPanelSection)) {
                    VStack(alignment: .leading, spacing: 16) {
                        mainPanelProviderCard(provider: .claude)
                        mainPanelProviderCard(provider: .codex)
                        mainPanelProviderCard(provider: .copilot)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var notificationsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                settingsSection(title: environment.localizer.text(.usageNotificationsSection)) {
                    settingsCard {
                        settingsRow(
                            title: environment.localizer.text(.notificationsAhead),
                            description: environment.localizer.text(.notificationsAheadDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsAhead), isOn: $environment.settings.preferences.showAheadNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }

                        settingsDivider()

                        settingsRow(
                            title: environment.localizer.text(.notificationsBehind),
                            description: environment.localizer.text(.notificationsBehindDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsBehind), isOn: $environment.settings.preferences.showBehindNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                    }
                }

                settingsSection(title: environment.localizer.text(.earlyResetNotificationsSection)) {
                    settingsCard {
                        settingsRow(
                            title: environment.localizer.text(.notificationsCodexReset),
                            description: environment.localizer.text(.notificationsCodexResetDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsCodexReset), isOn: $environment.settings.preferences.showCodexResetNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }

                        settingsDivider()

                        settingsRow(
                            title: environment.localizer.text(.notificationsClaudeReset),
                            description: environment.localizer.text(.notificationsClaudeResetDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsClaudeReset), isOn: $environment.settings.preferences.showClaudeResetNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                    }
                }

                settingsSection(title: environment.localizer.text(.scheduledResetNotificationsSection)) {
                    settingsCard {
                        settingsRow(
                            title: environment.localizer.text(.notificationsCodexScheduledReset),
                            description: environment.localizer.text(.notificationsCodexScheduledResetDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsCodexScheduledReset), isOn: $environment.settings.preferences.showCodexScheduledResetNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }

                        settingsDivider()

                        settingsRow(
                            title: environment.localizer.text(.notificationsClaudeScheduledReset),
                            description: environment.localizer.text(.notificationsClaudeScheduledResetDescription)
                        ) {
                            Toggle(environment.localizer.text(.notificationsClaudeScheduledReset), isOn: $environment.settings.preferences.showClaudeScheduledResetNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var logsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if logStore.entries.isEmpty {
                        Text(environment.localizer.text(.noLogs))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(logStore.entries.reversed()) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(logTimestamp(entry.timestampUTC)) • \(entry.level.rawValue.uppercased()) • \(entry.category)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.secondary.opacity(0.08))
                            )
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Spacer()

                Button(environment.localizer.text(.copyLogs)) {
                    let exportedLogs = logStore.exportText
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.declareTypes([.string], owner: nil)

                    if exportedLogs.isEmpty == false, pasteboard.setString(exportedLogs, forType: .string) {
                        statusMessage = environment.localizer.text(.logsCopied)
                    } else {
                        statusMessage = environment.localizer.text(.noLogs)
                    }
                }

                Button(environment.localizer.text(.clearLogs)) {
                    logStore.clear()
                    statusMessage = nil
                }
            }
        }
        .padding(20)
    }

    private var aboutTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(environment.localizer.text(.menuBarAppName))
                        .font(.title2.weight(.semibold))

                    Text("\(environment.localizer.text(.appVersion)) \(appVersion)")
                        .font(.body)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button(environment.localizer.text(.checkForUpdates)) {
                            Task {
                                await updateChecker.checkManually(localizer: environment.localizer)
                            }
                        }
                        .disabled(updateChecker.status == .checking)

                        if case let .available(release) = updateChecker.status {
                            Link(environment.localizer.text(.viewRelease), destination: release.pageURL)
                        }
                    }

                    updateStatusText

                    Toggle(
                        environment.localizer.text(.automaticallyCheckForUpdates),
                        isOn: $environment.settings.preferences.automaticallyCheckForUpdates
                    )
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .onChange(of: environment.settings.preferences.automaticallyCheckForUpdates) { _, isEnabled in
                        if isEnabled {
                            Task {
                                await updateChecker.checkIfDue(localizer: environment.localizer)
                            }
                        }
                    }

                    Text(environment.localizer.text(.automaticallyCheckForUpdatesDescription))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(environment.localizer.text(.projectSection))
                        .font(.headline)

                    Link(environment.localizer.text(.projectRepository), destination: projectURL)

                    Button(environment.localizer.text(.sponsor)) {
                        NSWorkspace.shared.open(sponsorURL)
                    }

                    Button(environment.localizer.text(.reportIssue)) {
                        NSWorkspace.shared.open(reportIssueURL)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(environment.localizer.text(.legalSection))
                        .font(.headline)

                    Text(environment.localizer.text(.logoDisclaimer))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var updateStatusText: some View {
        switch updateChecker.status {
        case .idle:
            EmptyView()
        case .checking:
            Text(environment.localizer.text(.checkingForUpdates))
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .upToDate:
            Text(environment.localizer.text(.updateUpToDate))
                .font(.footnote)
                .foregroundStyle(.secondary)
        case let .available(release):
            Text(environment.localizer.formatted(.updateAvailableFormat, release.version))
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .failed:
            Text(environment.localizer.text(.updateCheckFailed))
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    private func settingsSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .padding(.horizontal, cardContentInset)

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 12))
    }

    private func settingsRow<Control: View>(
        title: String,
        description: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body)

                if let description, description.isEmpty == false {
                    Text(description)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            control()
                .labelsHidden()
                .fixedSize()
                .pickerStyle(.menu)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, cardContentInset)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
    }

    private func settingsDivider() -> some View {
        Divider()
            .padding(.horizontal, cardContentInset)
    }

    private func providerSettingsCard<Content: View>(
        provider: ProviderID,
        isOn: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        settingsCard {
            HStack(spacing: 10) {
                ProviderIconView(provider: provider, size: 24)

                Text(provider.displayName(localizer: environment.localizer))
                    .font(.headline)

                Spacer(minLength: 12)

                Toggle(provider.displayName(localizer: environment.localizer), isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(.horizontal, cardContentInset)
            .padding(.vertical, 8)

            content()
        }
    }

    private func menuBarProviderCard(provider: ProviderID) -> some View {
        providerSettingsCard(
            provider: provider,
            isOn: visibilityBinding(for: provider, keyPath: \.visibleProviders)
        ) {
            if provider == .claude {
                settingsDivider()

                settingsRow(title: environment.localizer.text(.percentageShown)) {
                    Picker(environment.localizer.text(.claudeMenuBarMetric), selection: $environment.settings.preferences.claudeMenuBarMetric) {
                        Text(environment.localizer.claudeMenuBarMetricLabel(.weekly)).tag(ClaudeMenuBarMetric.weekly)
                        Text(environment.localizer.claudeMenuBarMetricLabel(.fiveHour)).tag(ClaudeMenuBarMetric.fiveHour)
                    }
                    .pickerStyle(.menu)
                    .controlSize(.regular)
                    .disabled(environment.settings.preferences.visibleProviders.contains(.claude) == false)
                }
            }

            if provider == .codex {
                settingsDivider()

                settingsRow(title: environment.localizer.text(.percentageShown)) {
                    Picker(environment.localizer.text(.codexMenuBarMetric), selection: $environment.settings.preferences.codexMenuBarMetric) {
                        Text(environment.localizer.codexMenuBarMetricLabel(.weekly)).tag(CodexMenuBarMetric.weekly)
                        Text(environment.localizer.codexMenuBarMetricLabel(.fiveHour)).tag(CodexMenuBarMetric.fiveHour)
                    }
                    .pickerStyle(.menu)
                    .controlSize(.regular)
                    .disabled(environment.settings.preferences.visibleProviders.contains(.codex) == false)
                }
            }

            if provider == .copilot {
                settingsDivider()

                settingsRow(title: environment.localizer.text(.valueShown)) {
                    copilotDisplayValuePicker(selection: $environment.settings.preferences.copilotMenuBarValue)
                        .disabled(environment.settings.preferences.visibleProviders.contains(.copilot) == false)
                }
            }
        }
    }

    private func mainPanelProviderCard(provider: ProviderID) -> some View {
        providerSettingsCard(
            provider: provider,
            isOn: visibilityBinding(for: provider, keyPath: \.visiblePanelProviders)
        ) {
            if provider == .copilot {
                settingsDivider()

                settingsRow(title: environment.localizer.text(.valueShown)) {
                    copilotDisplayValuePicker(selection: $environment.settings.preferences.copilotPanelValue)
                        .disabled(environment.settings.preferences.visiblePanelProviders.contains(.copilot) == false)
                }
            }

            if provider == .codex {
                settingsDivider()

                settingsRow(title: environment.localizer.text(.showCodexCredits)) {
                    optionalMetricVisibilityPicker(
                        title: environment.localizer.text(.showCodexCredits),
                        selection: $environment.settings.preferences.codexCreditsVisibility
                    )
                    .disabled(environment.settings.preferences.visiblePanelProviders.contains(.codex) == false)
                }

                settingsDivider()

                settingsRow(title: environment.localizer.text(.showCodexLimitResets)) {
                    optionalMetricVisibilityPicker(
                        title: environment.localizer.text(.showCodexLimitResets),
                        selection: $environment.settings.preferences.codexLimitResetsVisibility
                    )
                    .disabled(environment.settings.preferences.visiblePanelProviders.contains(.codex) == false)
                }

                settingsDivider()

                settingsRow(title: environment.localizer.text(.hideUnavailableCodexUsageLimits)) {
                    Toggle(
                        environment.localizer.text(.hideUnavailableCodexUsageLimits),
                        isOn: $environment.settings.preferences.hideUnavailableCodexUsageLimits
                    )
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(environment.settings.preferences.visiblePanelProviders.contains(.codex) == false)
                }
            }
        }
    }

    private func copilotDisplayValuePicker(selection: Binding<CopilotDisplayValue>) -> some View {
        Picker(environment.localizer.text(.valueShown), selection: selection) {
            ForEach(CopilotDisplayValue.allCases) { value in
                Text(
                    environment.localizer.copilotDisplayValueLabel(
                        value,
                        unit: environment.snapshot(for: .copilot)?.metric(.copilotMonthly)?.unit ?? .credits
                    )
                )
                .tag(value)
            }
        }
        .pickerStyle(.menu)
        .controlSize(.regular)
    }

    private func optionalMetricVisibilityPicker(
        title: String,
        selection: Binding<OptionalMetricVisibility>
    ) -> some View {
        Picker(title, selection: selection) {
            ForEach(OptionalMetricVisibility.allCases) { visibility in
                Text(environment.localizer.optionalMetricVisibilityLabel(visibility)).tag(visibility)
            }
        }
        .pickerStyle(.menu)
        .controlSize(.regular)
    }

    @ViewBuilder
    private func providerAccountGroup(provider: ProviderID, @ViewBuilder content: () -> some View) -> some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 12) {
                accountHeader(provider: provider)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, cardContentInset)
            .padding(.vertical, 12)
        }
    }

    private func visibilityBinding(
        for provider: ProviderID,
        keyPath: WritableKeyPath<DisplayPreferences, Set<ProviderID>>
    ) -> Binding<Bool> {
        Binding(
            get: {
                environment.settings.preferences[keyPath: keyPath].contains(provider)
            },
            set: { isVisible in
                var preferences = environment.settings.preferences
                var updated = preferences[keyPath: keyPath]

                if isVisible {
                    updated.insert(provider)
                } else if updated.count > 1 {
                    updated.remove(provider)
                }

                preferences[keyPath: keyPath] = updated
                environment.settings.preferences = preferences
            }
        )
    }

    private func accountHeader(provider: ProviderID) -> some View {
        ProviderHeaderView(provider: provider, title: provider.displayName(localizer: environment.localizer), subtitle: authStatusText(provider))
    }

    private func authStatusText(_ provider: ProviderID) -> String {
        if provider == .copilot && environment.copilotCredentialAvailability() == .unavailable {
            return environment.localizer.text(.copilotCredentialUnavailable)
        }
        switch environment.currentAuthState(for: provider) {
        case .signedOut:
            return environment.localizer.text(.signedOut)
        case .configured, .authenticated:
            return environment.localizer.text(.providerStatusOk)
        }
    }

    private func beginCopilotSignIn(to host: CopilotHost) {
        statusMessage = nil
        Task {
            await environment.signInToCopilot(host: host)
        }
    }

    private func logTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = environment.settings.preferences.language.locale
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        formatter.timeZone = .autoupdatingCurrent
        return formatter.string(from: date)
    }
}
