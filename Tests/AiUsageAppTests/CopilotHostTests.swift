import Testing
@testable import AiUsageApp

@MainActor
private final class DeferredCopilotRefreshProbe {
    private let expectedGeneration = 4
    private let expectedHost = CopilotHost.github
    private var generation = 4
    private var selectedHost = CopilotHost.github
    private var hasActiveToken = true
    private var continuation: CheckedContinuation<Void, Never>?

    var phase = CopilotSignInPhase.refreshing
    var isWaitingForRefresh = false

    func completeAfterDeferredRefresh() async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            isWaitingForRefresh = true
        }
        let isCurrent = CopilotSignInCompletionGuard.isCurrent(
            expectedGeneration: expectedGeneration,
            currentGeneration: generation,
            expectedHost: expectedHost,
            selectedHost: selectedHost,
            hasActiveToken: hasActiveToken
        )
        if CopilotSignInCompletionGuard.ownsAttempt(
            expectedGeneration: expectedGeneration,
            currentGeneration: generation
        ) {
            phase = .idle
        }
        return isCurrent
    }

    func beginNewAttemptWhileRefreshIsWaiting() {
        generation += 1
        phase = .authenticating
        let continuation = self.continuation
        self.continuation = nil
        isWaitingForRefresh = false
        continuation?.resume()
    }

    func signOutWhileRefreshIsWaiting() {
        generation += 1
        phase = .idle
        hasActiveToken = false
        let continuation = self.continuation
        self.continuation = nil
        isWaitingForRefresh = false
        continuation?.resume()
    }
}

@Suite("CopilotHostTests")
struct CopilotHostTests {
    @Test
    func normalizesPublicAndEnterpriseHosts() throws {
        #expect(CopilotHost(input: "github.com") == .github)
        #expect(CopilotHost(input: "HTTPS://GITHUB.COM/") == .github)
        #expect(CopilotHost(input: "https://my-company.ghe.com")?.host == "my-company.ghe.com")
    }

    @Test
    func rejectsUnsafeHostsAndUrlParts() {
        for input in [
            "http://github.com",
            "https://user@github.com",
            "github.com:443",
            "github.com/path",
            "github.com?next=evil.test",
            "github.com#fragment",
            "api.my-company.ghe.com",
            "api.ghe.com",
            "auth.ghe.com",
            "my-company.ghe.com.evil.test",
            "my-company.foo.ghe.com",
            "orange_france.ghe.com",
            "-tenant.ghe.com",
            "tenant-.ghe.com",
            "ghe.com",
        ] {
            #expect(CopilotHost(input: input) == nil, "accepted \(input)")
        }
    }

    @Test
    func signInCancellationIsAvailableOnlyWhileOAuthIsActive() {
        #expect(CopilotSignInCompletionGuard.ownsAttempt(expectedGeneration: 7, currentGeneration: 7))
        #expect(!CopilotSignInCompletionGuard.ownsAttempt(expectedGeneration: 7, currentGeneration: 8))
        #expect(CopilotSignInPhase.idle.canCancel == false)
        #expect(CopilotSignInPhase.authenticating.canCancel)
        #expect(CopilotSignInPhase.refreshing.canCancel == false)
    }

    @Test
    func rejectsLateSignInCompletionAfterSignOutOrHostChange() throws {
        let github = CopilotHost.github
        let enterprise = try #require(CopilotHost(input: "my-company.ghe.com"))

        #expect(!CopilotSignInCompletionGuard.isCurrent(
            expectedGeneration: 4,
            currentGeneration: 5,
            expectedHost: github,
            selectedHost: github,
            hasActiveToken: false
        ))
        #expect(!CopilotSignInCompletionGuard.isCurrent(
            expectedGeneration: 4,
            currentGeneration: 4,
            expectedHost: github,
            selectedHost: enterprise,
            hasActiveToken: true
        ))
        #expect(CopilotSignInCompletionGuard.isCurrent(
            expectedGeneration: 4,
            currentGeneration: 4,
            expectedHost: enterprise,
            selectedHost: enterprise,
            hasActiveToken: true
        ))
    }

    @Test
    @MainActor
    func rejectsLateCompletionWhenSignOutOccursDuringDeferredRefresh() async {
        let probe = DeferredCopilotRefreshProbe()
        let completion = Task { await probe.completeAfterDeferredRefresh() }
        while !probe.isWaitingForRefresh {
            await Task.yield()
        }

        probe.signOutWhileRefreshIsWaiting()

        let isCurrent = await completion.value
        #expect(isCurrent == false)
        #expect(probe.phase == .idle)
    }

    @Test
    @MainActor
    func oldRefreshCompletionDoesNotResetANewerAttemptPhase() async {
        let probe = DeferredCopilotRefreshProbe()
        let completion = Task { await probe.completeAfterDeferredRefresh() }
        while !probe.isWaitingForRefresh {
            await Task.yield()
        }
        probe.beginNewAttemptWhileRefreshIsWaiting()

        let isCurrent = await completion.value
        #expect(isCurrent == false)
        #expect(probe.phase == .authenticating)
    }

    @Test
    func keepsHistoricalPublicCredentialKeyAndScopesGheKeysByHost() throws {
        #expect(CopilotHost.github.tokenAccount == "copilot.github-oauth-token")
        let host = try #require(CopilotHost(input: "my-company.ghe.com"))
        #expect(host.tokenAccount == "copilot.my-company.ghe.com.oauth-token")
        #expect(host.copilotSettingsURL.absoluteString == "https://my-company.ghe.com/settings/copilot/features")
    }
}
