import AppKit
import SwiftUI

struct UsagePanelView: View {
    @ObservedObject var environment: AppEnvironment
    private let paceEvaluator = UsagePaceEvaluator()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(referenceDate: context.date)
        }
    }

    private func content(referenceDate: Date) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Divider()
            metricsSection(referenceDate: referenceDate)
            Divider()
            footer(referenceDate: referenceDate)
        }
        .padding(16)
        .frame(width: 420)
        .background(backgroundStyle, ignoresSafeAreaEdges: .all)
    }

    private var backgroundStyle: AnyShapeStyle {
        switch environment.settings.preferences.usagePanelBackgroundStyle {
        case .regularMaterial:
            return AnyShapeStyle(.regularMaterial)
        case .solidAdaptive:
            return AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(environment.localizer.text(.usagePanelTitle))
                .font(.headline)

            if shouldShowAuthenticationCallout {
                Text(environment.localizer.text(.authenticateInSettings))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func metricsSection(referenceDate: Date) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(visiblePanelProviders) { provider in
                providerSection(provider: provider, metrics: metrics(for: provider), referenceDate: referenceDate)
            }
        }
    }

    private func footer(referenceDate: Date) -> some View {
        HStack {
            Button(environment.localizer.text(.openSettings)) {
                environment.showSettings()
            }

            Spacer()

            Text(lastUpdateText(referenceDate: referenceDate))
                .font(.caption.weight(environment.isStale(referenceDate: referenceDate) ? .semibold : .regular))
                .foregroundStyle(environment.isStale(referenceDate: referenceDate) ? .red : .primary)
                .lineLimit(1)
                .layoutPriority(1)

            Button(environment.localizer.text(.refreshNow)) {
                Task {
                    await environment.refreshNow()
                }
            }
            .disabled(environment.isRefreshing)
        }
    }

    private func providerSection(provider: ProviderID, metrics: [UsageMetricKind], referenceDate: Date) -> some View {
        let snapshot = environment.snapshot(for: provider)

        return VStack(alignment: .leading, spacing: 12) {
            ProviderHeaderView(
                provider: provider,
                title: provider.displayName(localizer: environment.localizer),
                subtitle: nil,
                externalLinkURL: provider == .copilot
                    ? environment.settings.copilotHost.copilotSettingsURL
                    : provider.usageSettingsURL
            )

            providerIssue(provider: provider, snapshot: snapshot)

            if snapshot?.shouldShowUsageMetrics != false,
               provider != .claude || (environment.claudeSignInError == nil && !environment.isReconnectingClaude) {
                ForEach(metrics, id: \.self) { kind in
                    metricCard(kind: kind, referenceDate: referenceDate)
                }
            }
        }
    }

    private func metricCard(kind: UsageMetricKind, referenceDate: Date) -> some View {
        let snapshot = environment.snapshot(for: kind.provider)
        let metric = snapshot?.metric(kind)
        let paceAssessment = metric.flatMap { paceEvaluator.assess(metric: $0, now: referenceDate) }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title(for: kind))
                    .font(.subheadline.weight(.medium))

                Spacer()

                Text(valueText(for: kind, metric: metric))
                    .font(.system(.body, design: .rounded).weight(.semibold))
                    .monospacedDigit()
            }

            if kind != .codexCredits && kind != .codexLimitResets {
                VStack(alignment: .leading, spacing: 4) {
                    RemainingProgressBar(
                        fraction: metric?.remainingFraction,
                        colorStyle: environment.settings.preferences.usageBarColorStyle
                    )

                    if let paceAssessment {
                        TimeRemainingProgressBar(
                            fraction: paceAssessment.expectedRemaining,
                            isEmphasized: paceAssessment.state != .onTrack,
                            colorStyle: environment.settings.preferences.usageBarColorStyle
                        )
                    }
                }
            }

            if let resetText = resetText(for: metric, referenceDate: referenceDate) {
                Text(resetText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func title(for kind: UsageMetricKind) -> String {
        environment.localizer.metricTitle(for: kind)
    }

    private func valueText(for kind: UsageMetricKind, metric: UsageMetric?) -> String {
        if kind == .copilotMonthly, environment.settings.preferences.copilotPanelValue == .remainingValue {
            return UsageAmountTextFormatter(locale: environment.settings.preferences.language.locale)
                .string(remaining: metric?.remainingValue, total: metric?.totalValue)
        }

        if kind == .copilotMonthly, environment.settings.preferences.copilotPanelValue == .remainingDollars {
            return DollarTextFormatter(locale: environment.settings.preferences.language.locale)
                .string(remaining: metric?.remainingDollars, total: metric?.totalDollars)
        }

        guard let metric else {
            return missingValueText(for: kind)
        }

        if kind == .copilotMonthly, let fraction = metric.remainingFraction {
            return "\(Int((fraction * 100).rounded()))%"
        }

        switch metric.unit {
        case .percentage, .requests:
            if let fraction = metric.remainingFraction {
                return "\(Int((fraction * 100).rounded()))%"
            }

            if let value = metric.remainingValue {
                return numberFormatter.string(from: NSNumber(value: value)) ?? environment.localizer.text(.unavailable)
            }

            return missingValueText(for: kind)
        case .credits:
            if let value = metric.remainingValue {
                return numberFormatter.string(from: NSNumber(value: value)) ?? environment.localizer.text(.unavailable)
            }

            return "-"
        }
    }

    private func resetText(for metric: UsageMetric?, referenceDate: Date) -> String? {
        guard let metric else {
            return environment.localizer.text(.authenticationRequired)
        }

        guard let resetAtUTC = metric.resetAtUTC else {
            return nil
        }

        return "\(environment.localizer.text(.resetAt)): \(resetDateFormatter.string(from: resetAtUTC, now: referenceDate))"
    }

    private func lastUpdateText(referenceDate: Date) -> String {
        guard let lastRefreshAtUTC = environment.lastRefreshAtUTC else {
            return "\(environment.localizer.text(.lastUpdate)): \(environment.localizer.text(.notConfigured))"
        }

        return "\(environment.localizer.text(.lastUpdate)): \(relativeFormatter.localizedString(for: lastRefreshAtUTC, relativeTo: referenceDate))"
    }

    private var shouldShowAuthenticationCallout: Bool {
        visiblePanelProviders.allSatisfy { provider in
            if provider == .copilot && environment.copilotCredentialAvailability() == .unavailable {
                return false
            }
            return environment.currentAuthState(for: provider) == .signedOut
        }
    }

    private var visiblePanelProviders: [ProviderID] {
        environment.settings.preferences.visiblePanelProviders
            .sorted { $0.rawValue < $1.rawValue }
    }

    private func metrics(for provider: ProviderID) -> [UsageMetricKind] {
        let metrics: [UsageMetricKind]
        switch provider {
        case .claude:
            metrics = [.claudeFiveHour, .claudeWeekly]
        case .codex:
            var codexMetrics: [UsageMetricKind] = [.codexFiveHour, .codexWeekly]

            if shouldShowOptionalMetric(.codexCredits, visibility: environment.settings.preferences.codexCreditsVisibility) {
                codexMetrics.append(.codexCredits)
            }

            if shouldShowOptionalMetric(.codexLimitResets, visibility: environment.settings.preferences.codexLimitResetsVisibility) {
                codexMetrics.append(.codexLimitResets)
            }

            metrics = codexMetrics
        case .copilot:
            metrics = [.copilotMonthly]
        }

        guard provider == .codex,
              environment.settings.preferences.hideUnavailableCodexUsageLimits,
              let snapshot = environment.snapshot(for: .codex) else {
            return metrics
        }

        return metrics.filter { kind in
            snapshot.shouldHideUnavailableCodexUsageLimit(kind) == false
        }
    }

    private func shouldShowOptionalMetric(_ kind: UsageMetricKind, visibility: OptionalMetricVisibility) -> Bool {
        switch visibility {
        case .always:
            return true
        case .onlyWhenAboveZero:
            return (environment.snapshot(for: kind.provider)?.metric(kind)?.remainingValue ?? 0) > 0
        case .never:
            return false
        }
    }

    @ViewBuilder
    private func providerIssue(provider: ProviderID, snapshot: ProviderSnapshot?) -> some View {
        if provider == .copilot && environment.copilotCredentialAvailability() == .unavailable {
            Text(environment.localizer.text(.copilotCredentialUnavailable))
                .font(.footnote)
                .foregroundStyle(.red)
        } else if provider == .claude, snapshot?.requiresClaudeSignIn == true || environment.isReconnectingClaude || environment.claudeSignInError != nil {
            ClaudeConnectionView(environment: environment)
        } else if let snapshot {
            switch snapshot.fetchState {
            case .ok:
                EmptyView()
            case .missingAuth:
                Text("\(provider.displayName(localizer: environment.localizer)): \(environment.localizer.text(.authenticationRequired))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .failed:
                Text(localizedErrorDescription(for: snapshot))
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private func localizedErrorDescription(for snapshot: ProviderSnapshot) -> String {
        if snapshot.provider == .copilot {
            if snapshot.errorDescription == environment.localizer.text(.copilotAccountRollbackFailed) {
                return environment.localizer.text(.copilotAccountRollbackFailed)
            }
            return environment.localizer.text(.copilotQuotaRefreshFailed)
        }
        guard let errorDescription = snapshot.errorDescription else {
            return environment.localizer.text(.fetchFailed)
        }

        return environment.localizer.errorDescription(errorDescription)
    }

    private func missingValueText(for kind: UsageMetricKind) -> String {
        switch kind {
        case .codexCredits, .codexLimitResets:
            return "-"
        case .codexFiveHour, .codexWeekly, .claudeFiveHour, .claudeWeekly, .copilotMonthly:
            return "-%"
        }
    }

    private var resetDateFormatter: ResetDateTextFormatter {
        ResetDateTextFormatter(
            locale: environment.settings.preferences.language.locale,
            timeZone: .autoupdatingCurrent
        )
    }

    private var relativeFormatter: RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = environment.settings.preferences.language.locale
        formatter.unitsStyle = .full
        return formatter
    }

    private var numberFormatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.locale = environment.settings.preferences.language.locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }
}
