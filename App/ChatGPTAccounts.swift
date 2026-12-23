import Foundation

// One active session. Signing out clears credentials while preserving the
// registration so the same workspace can be authorized again on this phone.
struct ChatGPTAccounts: Codable {
    // Public native OAuth client used by the legacy Codex browser flow.
    static let codexClient = "app_EMoamEEZ73f0CkXaXp7hrann"

    struct Tokens: Codable {
        let access, refresh, id, scope: String
        let expires: Date
    }

    struct Account: Codable {
        let client: String
        var subject: String?
        var label: String
        var tokens: Tokens?
        var codexAccountID: String?
        var isCodex: Bool { client == ChatGPTAccounts.codexClient }
    }

    private(set) var accounts: [Account] = []
    private var selected: String?
    var current: Account? { accounts.first { $0.client == selected } }

    func accepts(client: String, subject: String) -> Bool {
        guard let saved = accounts.first(where: { $0.client == client })?.subject else { return true }
        return saved == subject
    }

    mutating func remember(_ record: Account) {
        // A fixed public client ID does not identify a workspace. Only keep
        // the active Codex session, never reuse its identity on another login.
        if record.isCodex && record.tokens == nil {
            accounts.removeAll { $0.isCodex }
            selected = accounts.last?.client
            return
        }
        if let index = accounts.firstIndex(where: { $0.client == record.client }) {
            accounts[index] = record
        } else {
            accounts.append(record)
        }
        selected = record.client
    }
}
