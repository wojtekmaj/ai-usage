import CryptoKit
import Foundation

// This token-derived verifier is persisted locally only for equality checks; never display or log it.
// OAuth tokens have high entropy, but the digest still enables correlation and remains sensitive metadata.
// A vault-bound random session ID would remove that verifier but requires changing legacy credential serialization.
enum CopilotSnapshotIdentity {
    static func make(host: CopilotHost, token: String?) -> String? {
        guard let token else { return nil }
        let normalizedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedToken.isEmpty == false else { return nil }
        let digest = SHA256.hash(data: Data(normalizedToken.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        return "\(host.host):\(fingerprint)"
    }
}
