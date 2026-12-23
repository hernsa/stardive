import Foundation
import Network
import SafariServices
import UIKit

/// Use a system browser in the foreground so iOS keeps the loopback server running.
@MainActor
final class ChatGPTAuthBrowser: NSObject, @preconcurrency SFSafariViewControllerDelegate {
    struct Grant {
        let client: String
        let redirect: String
        let code: String
    }

    private var pending: CheckedContinuation<Grant, Error>?
    private var listener: NWListener?
    private var browser: SFSafariViewController?
    private var timeout: Task<Void, Never>?
    private var connections = [ObjectIdentifier: NWConnection]()
    private let state = UUID().uuidString
    private var redirect = ""
    private var client: String?

    private enum CallbackError: Error { case portBusy }
    private var legacy: Bool { client == ChatGPTAccounts.codexClient }

    func authorize(client: String?, host: String, nonce: String, challenge: String) async throws -> Grant {
        self.client = client
        do {
            return try await listen(port: legacy ? 1455 : .any, host: host, nonce: nonce, challenge: challenge)
        } catch CallbackError.portBusy {
            guard legacy else { throw ChatGPTAuthError.browser }
            return try await listen(port: 1457, host: host, nonce: nonce, challenge: challenge)
        }
    }

    private func listen(port: NWEndpoint.Port, host: String, nonce: String, challenge: String) async throws -> Grant {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let server = try NWListener(using: parameters)
        listener = server
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            server.stateUpdateHandler = { [weak self] status in
                Task { @MainActor in
                    guard let self, self.pending != nil else { return }
                    switch status {
                    case .ready:
                        self.open(host: host, nonce: nonce, challenge: challenge)
                    case .failed(.posix(.EADDRINUSE)) where port == 1455:
                        self.finish(.failure(CallbackError.portBusy))
                    case .failed:
                        self.finish(.failure(ChatGPTAuthError.browser))
                    default: break
                    }
                }
            }
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                self?.finish(.failure(ChatGPTAuthError.browser))
            }
            server.start(queue: .main)
        }
    }

    private func open(host: String, nonce: String, challenge: String) {
        guard browser == nil else { return }
        guard let port = listener?.port,
              var presenter = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
        else { finish(.failure(ChatGPTAuthError.browser)); return }
        while let next = presenter.presentedViewController { presenter = next }
        redirect = "http://127.0.0.1:\(port.rawValue)/auth/callback"
        var fields = [
            "client_id": client ?? "dynamic_agent_client", "ext_agent_host_id": host,
            "response_type": "code", "redirect_uri": redirect, "state": state, "nonce": nonce,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "resource": "https://api.openai.com/v1", "code_challenge_method": "S256",
            "code_challenge": challenge
        ]
        if client == nil { fields["agent_name_hint"] = "Stardive" }
        var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        if legacy {
            redirect = "http://localhost:\(port.rawValue)/auth/callback"
            url = URLComponents(string: "https://auth.openai.com/oauth/authorize")!
            fields = [
                "client_id": ChatGPTAccounts.codexClient, "response_type": "code",
                "redirect_uri": redirect, "state": state, "nonce": nonce,
                "scope": "openid profile email offline_access",
                "code_challenge_method": "S256", "code_challenge": challenge,
                "id_token_add_organizations": "true", "codex_cli_simplified_flow": "true",
                "originator": "stardive"
            ]
        }
        url.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let target = url.url else { finish(.failure(ChatGPTAuthError.browser)); return }
        let safari = SFSafariViewController(url: target)
        safari.delegate = self
        safari.modalPresentationStyle = .fullScreen
        browser = safari
        presenter.present(safari, animated: true)
    }

    private func accept(_ connection: NWConnection) {
        guard pending != nil, connections.count < 12 else { connection.cancel(); return }
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: .main)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ input: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.pending != nil else { connection.cancel(); return }
                let request = input + (data ?? Data())
                if request.count <= 16384, request.range(of: Data("\r\n\r\n".utf8)) == nil,
                   !done, error == nil {
                    self.read(connection, request)
                    return
                }
                self.connections.removeValue(forKey: ObjectIdentifier(connection))
                guard request.count <= 16384, let line = String(decoding: request, as: UTF8.self)
                    .components(separatedBy: "\r\n").first, let result = self.parse(line)
                else { connection.cancel(); return }
                let response = "HTTP/1.1 200 OK\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Type: text/plain\r\n\r\nReturn to Stardive."
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                self.finish(result)
            }
        }
    }

    private func parse(_ line: String) -> Result<Grant, Error>? {
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?"),
              let query = URLComponents(string: String(parts[1]))?.queryItems else { return nil }
        var fields = [String: String]()
        for item in query {
            guard fields[item.name] == nil else { return nil }
            fields[item.name] = item.value ?? ""
        }
        guard fields["state"] == state else { return nil }
        if fields["error"] != nil { return .failure(ChatGPTAuthError.denied) }
        guard let code = fields["code"], !code.isEmpty, let issued = fields["client_id"] ?? client,
              !issued.isEmpty, issued != "dynamic_agent_client", (issued == ChatGPTAccounts.codexClient) == legacy, client == nil || issued == client
        else { return .failure(ChatGPTAuthError.identity) }
        return .success(Grant(client: issued, redirect: redirect, code: code))
    }

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) { cancel() }
    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<Grant, Error>) {
        guard let pending else { return }
        self.pending = nil
        timeout?.cancel()
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        browser?.dismiss(animated: true)
        browser = nil
        pending.resume(with: result)
    }
}
