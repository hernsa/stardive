import Foundation

@main
struct CheckAccounts {
    static func main() throws {
        var store = ChatGPTAccounts()
        let first = ChatGPTAccounts.Account(client: "a", subject: "user", label: "Personal")
        var second = ChatGPTAccounts.Account(client: "b", subject: "user", label: "Work")
        store.remember(first)
        store.remember(second)
        second.label = "Business"
        store.remember(second)
        let data = try JSONEncoder().encode(store)
        store = try JSONDecoder().decode(ChatGPTAccounts.self, from: data)
        precondition(store.accounts.count == 2 && store.current?.client == "b")
        precondition(store.accounts.map(\.label) == ["Personal", "Business"])
        precondition(store.accepts(client: "a", subject: "user"))
        precondition(!store.accepts(client: "a", subject: "other"))
        precondition(store.accepts(client: "c", subject: "other"))
        store.remember(first)
        precondition(store.current?.label == "Personal")
        var legacy = ChatGPTAccounts.Account(client: ChatGPTAccounts.codexClient, subject: "other", label: "Codex")
        legacy.tokens = .init(access: "test", refresh: "test", id: "test", scope: "", expires: Date())
        store.remember(legacy)
        precondition(store.current?.isCodex == true && store.accounts.count == 3)
        legacy.tokens = nil
        store.remember(legacy)
        precondition(store.accounts.count == 2 && store.current?.isCodex == false)
        print("ChatGPT registration isolation passed")
    }
}
