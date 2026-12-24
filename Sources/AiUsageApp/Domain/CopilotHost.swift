import Foundation

struct CopilotHost: Equatable, Sendable {
    let host: String

    static let github = CopilotHost(host: "github.com")

    init?(input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { "?#@".contains($0) }) else {
            return nil
        }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let rawHost = components.host,
              rawHost.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            return nil
        }

        let normalizedHost = rawHost.lowercased()
        guard normalizedHost == "github.com" || Self.isGHEHost(normalizedHost) else {
            return nil
        }
        host = normalizedHost
    }

    private init(host: String) {
        self.host = host
    }

    var isGitHub: Bool { host == "github.com" }

    var tokenAccount: String {
        isGitHub ? "copilot.github-oauth-token" : "copilot.\(host).oauth-token"
    }

    var copilotSettingsURL: URL {
        URL(string: "https://\(host)/settings/copilot/features")!
    }

    var verificationURL: URL {
        URL(string: "https://\(host)/login/device")!
    }

    private static func isGHEHost(_ host: String) -> Bool {
        guard let tenant = host.stripSuffix(".ghe.com"),
              tenant != "api",
              tenant != "auth" else {
            return false
        }
        let bytes = Array(tenant.utf8)
        guard !bytes.isEmpty, bytes.count <= 63,
              bytes[0].isASCIIAlphaNumeric,
              bytes[bytes.count - 1].isASCIIAlphaNumeric else {
            return false
        }
        return bytes.allSatisfy { $0.isASCIIAlphaNumeric || $0 == 45 }
    }
}

enum CopilotSignInPhase: Equatable {
    case idle
    case authenticating
    case refreshing

    var canCancel: Bool { self == .authenticating }
}

enum CopilotSignInCompletionGuard {
    static func ownsAttempt(expectedGeneration: Int, currentGeneration: Int) -> Bool {
        expectedGeneration == currentGeneration
    }

    static func isCurrent(
        expectedGeneration: Int,
        currentGeneration: Int,
        expectedHost: CopilotHost,
        selectedHost: CopilotHost,
        hasActiveToken: Bool
    ) -> Bool {
        ownsAttempt(expectedGeneration: expectedGeneration, currentGeneration: currentGeneration)
            && expectedHost == selectedHost
            && hasActiveToken
    }
}

private extension String {
    func stripSuffix(_ suffix: String) -> String? {
        guard hasSuffix(suffix) else { return nil }
        return String(dropLast(suffix.count))
    }
}

private extension UInt8 {
    var isASCIIAlphaNumeric: Bool {
        (48...57).contains(self) || (65...90).contains(self) || (97...122).contains(self)
    }
}
