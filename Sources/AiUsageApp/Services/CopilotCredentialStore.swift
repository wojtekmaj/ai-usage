import Foundation

enum CopilotCredentialAvailability: Equatable {
    case available
    case missing
    case unavailable
}

@MainActor
protocol CopilotCredentialStore {
    func loadString(account: String, allowInteraction: Bool) throws -> String?
    func save(string: String, account: String, allowInteraction: Bool) throws
    func delete(account: String) throws
}

extension CopilotCredentialStore {
    func loadString(account: String) throws -> String? {
        try loadString(account: account, allowInteraction: true)
    }

    func save(string: String, account: String) throws {
        try save(string: string, account: account, allowInteraction: true)
    }
}

extension KeychainStore: CopilotCredentialStore {}
