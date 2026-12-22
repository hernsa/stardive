import Foundation

// One active session. Signing out clears credentials while preserving the
// registration so the same workspace can be authorized again on this phone.
struct ChatGPTAccounts: Codable {
    struct Tokens: Codable {
        let access, refresh, id, scope: String
        let expires: Date
    }

    struct Account: Codable {
        let client: String
        var subject: String?
        var label: String
        var tokens: Tokens?
    }

    private(set) var accounts: [Account] = []
    private var selected: String?
    var current: Account? { accounts.first { $0.client == selected } }

    func accepts(client: String, subject: String) -> Bool {
        guard let saved = accounts.first(where: { $0.client == client })?.subject else { return true }
        return saved == subject
    }

    mutating func remember(_ record: Account) {
        if let index = accounts.firstIndex(where: { $0.client == record.client }) {
            accounts[index] = record
        } else {
            accounts.append(record)
        }
        selected = record.client
    }
}
