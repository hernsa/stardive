import ActionModels
import Combine
import CryptoKit
import Foundation

enum ChatGPTAuthError: LocalizedError {
    case browser, identity, denied, keychain, login, network
    var errorDescription: String? {
        switch self {
        case .browser: "Couldn’t finish browser sign-in. Keep Stardive open and try again."
        case .identity: "Couldn’t verify your ChatGPT account. Try signing in again."
        case .denied: "ChatGPT plan use wasn’t granted. Check your workspace permissions or try another workspace."
        case .keychain: "Couldn’t update the iPhone Keychain."
        case .login: "Sign in to ChatGPT again in Stardive."
        case .network: "Couldn’t reach ChatGPT. Check your connection and retry."
        }
    }
}

@MainActor
final class ChatGPTAuth: ObservableObject {
    static let shared = ChatGPTAuth()
    @Published private(set) var isSignedIn = false
    @Published private(set) var isBusy = false
    @Published private(set) var signingOut = false
    @Published private(set) var errorMessage: String?
    private typealias Tokens = ChatGPTAccounts.Tokens
    private typealias Account = ChatGPTAccounts.Account
    @Published private var store = ChatGPTAccounts()
    private var account: Account? { store.current }
    var isCodex: Bool { account?.isCodex == true }
    var route: ChatGPTActionModel.Route {
        isCodex ? .codex(accountID: account?.codexAccountID) : .plan
    }
    var activeLabel: String { account?.label ?? "ChatGPT" }
    var labels: [String] { store.accounts.map(\.label) }

    func rename(_ value: String) {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isBusy, renewal == nil, var current = account, !label.isEmpty,
              label.count <= 40, !labels.contains(label) else { return }
        current.label = label
        do { try save(current) }
        catch { errorMessage = ChatGPTAuthError.keychain.localizedDescription }
    }

    private struct Reply: Decodable {
        let access_token: String
        let expires_in: Double?
        let id_token, scope, refresh_token: String?
    }
    private var browser: ChatGPTAuthBrowser?
    private var renewal: Task<String, Error>?
    private let session = URLSession(configuration: .ephemeral)

    private init() {
        if let json = SecretStore.get(.chatGPTAccount) {
            store = (try? JSONDecoder().decode(ChatGPTAccounts.self, from: Data(json.utf8))) ?? ChatGPTAccounts()
            isSignedIn = account?.tokens != nil
        }
    }

    private func save(_ record: Account) throws {
        var next = store
        next.remember(record)
        let json = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        guard SecretStore.set(json, for: .chatGPTAccount) else { throw ChatGPTAuthError.keychain }
        store = next
        isSignedIn = record.tokens != nil
    }

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func signIn(savedLabel: String? = nil, legacy: Bool = false) async {
        guard !isBusy, !isSignedIn else { return }
        errorMessage = nil
        isBusy = true
        defer { browser = nil; isBusy = false }
        let previous = store.accounts.first { $0.label == savedLabel }
        let defaults = UserDefaults.standard
        let host = defaults.string(forKey: "chatgpt.host") ?? "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(host, forKey: "chatgpt.host")
        let nonce = UUID().uuidString
        let verifier = base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let login = ChatGPTAuthBrowser()
        browser = login
        do {
            let grant = try await login.authorize(client: legacy ? ChatGPTAccounts.codexClient : previous?.client, host: host, nonce: nonce, challenge: challenge)
            var record: Account
            if legacy {
                record = Account(client: grant.client, label: "Codex")
            } else if let known = store.accounts.first(where: { $0.client == grant.client }) {
                record = known
            } else {
                var number = labels.count + 1
                while labels.contains("Workspace \(number)") { number += 1 }
                record = Account(client: grant.client, label: "Workspace \(number)")
                // Retry a failed exchange with the issued ID, never the bootstrap ID.
                try save(record)
            }
            let reply = try await exchange(["grant_type": "authorization_code", "client_id": grant.client,
                                            "code": grant.code, "code_verifier": verifier, "redirect_uri": grant.redirect])
            guard let id = reply.id_token else { throw ChatGPTAuthError.identity }
            let subject = try await ChatGPTAuthIdentity.subject(idToken: id, client: grant.client, nonce: nonce)
            guard store.accepts(client: grant.client, subject: subject) else { throw ChatGPTAuthError.identity }
            let tokens = try validated(reply, previous: nil, legacy: legacy)
            if legacy {
                record.codexAccountID = ChatGPTAuthIdentity.accountID(id) ?? ChatGPTAuthIdentity.accountID(tokens.access)
            }
            guard browser === login else { throw CancellationError() }
            record.subject = subject
            sessionID = UUID()
            record.tokens = tokens
            try save(record)
        } catch is CancellationError {
        } catch {
            errorMessage = ((error as? ChatGPTAuthError) ?? .network).localizedDescription
        }
    }

    func cancel() {
        browser?.cancel()
        browser = nil
    }

    private func post(_ endpoint: String, fields: [String: String]) async throws -> (Data, Int) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = fields.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        let legacy = fields["client_id"] == ChatGPTAccounts.codexClient
        let base = legacy ? "https://auth.openai.com/oauth/" : "https://auth.openai.com/api/accounts/oauth/"
        var request = URLRequest(url: URL(string: base + endpoint)!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func exchange(_ fields: [String: String]) async throws -> Reply {
        var fields = fields
        if fields["client_id"] != ChatGPTAccounts.codexClient {
            fields["resource"] = "https://api.openai.com/v1"
        }
        let (data, status) = try await post("token", fields: fields)
        guard status == 200 else {
            if status == 400 || status == 401 { throw ChatGPTAuthError.login }
            if status == 403 { throw ChatGPTAuthError.denied }
            throw ChatGPTAuthError.network
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    private func validated(_ reply: Reply, previous: Tokens?, legacy: Bool) throws -> Tokens {
        let scope = reply.scope ?? previous?.scope ?? ""
        let lifetime = reply.expires_in ?? (legacy ? 3600 : 0)
        guard legacy || scope.split(separator: " ").contains("chatgpt.tokens.use.direct") else { throw ChatGPTAuthError.denied }
        guard let refresh = reply.refresh_token ?? previous?.refresh, !refresh.isEmpty,
              let id = previous?.id ?? reply.id_token, !reply.access_token.isEmpty, lifetime > 0
        else { throw ChatGPTAuthError.login }
        return Tokens(access: reply.access_token, refresh: refresh, id: id, scope: scope,
                      expires: Date().addingTimeInterval(lifetime))
    }

    private(set) var sessionID = UUID()

    func accessToken(for expected: UUID) async throws -> String {
        guard expected == sessionID else { throw CancellationError() }
        let token = try await accessToken()
        guard expected == sessionID, isSignedIn else { throw CancellationError() }
        return token
    }

    private func accessToken() async throws -> String {
        guard !isBusy, var current = account, let tokens = current.tokens else { throw ChatGPTAuthError.login }
        if tokens.expires.timeIntervalSinceNow > 90 { return tokens.access }
        if let renewal { return try await renewal.value }
        let task = Task<String, Error> {
            defer { renewal = nil }
            do {
                let reply = try await exchange(["grant_type": "refresh_token", "client_id": current.client,
                                                "refresh_token": tokens.refresh])
                let replacement = try validated(reply, previous: tokens, legacy: current.isCodex)
                current.tokens = replacement
                try save(current)
                guard !isBusy else { throw CancellationError() }
                return replacement.access
            } catch ChatGPTAuthError.login {
                current.tokens = nil
                try save(current)
                throw ChatGPTAuthError.login
            }
        }
        renewal = task
        return try await task.value
    }

    func signOut() {
        guard !isBusy, isSignedIn else { return }
        isBusy = true
        sessionID = UUID()
        signingOut = true
        isSignedIn = false
        errorMessage = nil
        Task {
            defer { signingOut = false; isBusy = false }
            _ = await renewal?.result
            guard var current = account, let tokens = current.tokens else { return }
            isSignedIn = false
            var revoked = false
            for attempt in 0...1 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                let result = try? await post("revoke", fields: ["token": tokens.refresh,
                                      "token_type_hint": "refresh_token", "client_id": current.client])
                if result?.1 == 200 { revoked = true; break }
            }
            current.tokens = nil
            do { try save(current) }
            catch {
                isSignedIn = true
                errorMessage = ChatGPTAuthError.keychain.localizedDescription
                return
            }
            if !revoked && current.isCodex {
                errorMessage = "Signed out locally. Couldn’t confirm Codex session revocation."
            } else if !revoked { errorMessage = "Signed out locally. Disconnect Stardive in ChatGPT Settings to confirm revocation." }
        }
    }
}
