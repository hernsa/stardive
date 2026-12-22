import Foundation

enum KeyProvider: String, CaseIterable {
    case openRouter = "OpenRouter"
    case openAI = "OpenAI"
    case google = "Google Gemini"
    case soniox = "Soniox"

    var account: SecretStore.Name {
        switch self {
        case .openRouter: .openrouter
        case .openAI: .openai
        case .google: .google
        case .soniox: .soniox
        }
    }

    var dashboard: URL {
        let url: String
        switch self {
        case .openRouter: url = "https://openrouter.ai/settings/keys"
        case .openAI: url = "https://platform.openai.com/api-keys"
        case .google: url = "https://aistudio.google.com/apikey"
        case .soniox: url = "https://console.soniox.com/"
        }
        return URL(string: url)!
    }

    var detail: String {
        switch self {
        case .openRouter: "Actions and voice input"
        case .openAI, .google: "Direct API for actions"
        case .soniox: "Optional live transcription"
        }
    }

    static func cleaned(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return value
    }

    func request(key: String) -> URLRequest {
        let endpoint: URL
        switch self {
        case .openRouter: endpoint = URL(string: "https://openrouter.ai/api/v1/key")!
        case .openAI: endpoint = ActionBackend.openAI.baseURL!.appendingPathComponent("models")
        case .google: endpoint = ActionBackend.google.baseURL!.appendingPathComponent("models")
        case .soniox: endpoint = URL(string: "https://api.soniox.com/v1/models")!
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    enum Check: Equatable {
        case accepted, rejected, limited, unavailable, offline

        var message: String {
            switch self {
            case .accepted: "Connection successful. Key accepted."
            case .rejected: "Access denied. Check the key and its permissions."
            case .limited: "Too many requests. Try again later."
            case .unavailable: "Couldn’t verify this key. Try again later."
            case .offline: "Couldn’t connect. Check your internet connection."
            }
        }
    }

    func result(status: Int, data: Data) -> Check {
        switch status {
        case 401, 403: return .rejected
        case 429: return .limited
        case 200:
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let valid: Bool
            switch self {
            case .openRouter: valid = json?["data"] is [String: Any]
            case .openAI, .google: valid = json?["data"] is [[String: Any]]
            case .soniox: valid = json?["models"] is [[String: Any]]
            }
            return valid ? .accepted : .unavailable
        default: return .unavailable
        }
    }

    func check(key: String) async -> Check {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request(key: key), delegate: NoRedirects())
            guard let http = response as? HTTPURLResponse else { return .unavailable }
            return result(status: http.statusCode, data: data)
        } catch {
            return .offline
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
