import Foundation
import StardiveProtocol

/// Plan-backed Responses API. The caller supplies fresh OAuth credentials per turn.
public struct ChatGPTActionModel: ActionModel {
    public struct Entry: Sendable {
        public let slug: String
        public let displayName: String
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    public enum Route: Sendable {
        case plan
        case codex(accountID: String?)

        func request(path: String, token: String) -> URLRequest {
            var request: URLRequest
            switch self {
            case .plan:
                request = URLRequest(url: URL(string: "https://api.openai.com/v1/" + path)!)
            case .codex(let accountID):
                let query = path == "models" ? "?client_version=0.180.0" : ""
                request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/codex/" + path + query)!)
                request.setValue("stardive", forHTTPHeaderField: "originator")
                request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
    }

    private let route: Route
    private let model: String
    private let accessToken: @Sendable () async throws -> String
    public var name: String { model.isEmpty ? "ChatGPT" : "ChatGPT · \(model)" }

    public init(model: String, route: Route = .plan, accessToken: @escaping @Sendable () async throws -> String) {
        self.route = route
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessToken = accessToken
    }

    public static func models(accessToken: String, route: Route = .plan) async throws -> [String] {
        let entries = try await catalog(accessToken: accessToken, route: route)
        return entries.map(\.slug)
    }

    public static func catalog(accessToken: String, route: Route = .plan) async throws -> [Entry] {
        let request = route.request(path: "models", token: accessToken)
        let (data, response) = try await session.data(for: request)
        try validate(response)
        return try decodeCatalog(data)
    }

    static func decodeCatalog(_ data: Data) throws -> [Entry] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let rows = root?["models"] as? [[String: Any]] ?? []
        let entries = rows.compactMap { row -> Entry? in
            guard row["visibility"] as? String == "list",
                  let slug = row["slug"] as? String, !slug.isEmpty else { return nil }
            return Entry(slug: slug, displayName: row["display_name"] as? String ?? slug)
        }
        guard !entries.isEmpty else {
            throw ActionModelError.badReply("No models available. Check ChatGPT plan access for this workspace.")
        }
        return entries
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ActionModelError.network("Missing HTTP response")
        }
        switch http.statusCode {
        case 200..<300: return
        case 401: throw ActionModelError.http(status: 401, message: "Sign in to ChatGPT again.")
        case 403: throw ActionModelError.http(status: 403, message: "Check ChatGPT plan and workspace permissions.")
        case 429: throw ActionModelError.rateLimited(retryAfter: nil, message: "Check ChatGPT usage limits.")
        default: throw ActionModelError.http(status: http.statusCode, message: "ChatGPT request failed. Check the selected model.")
        }
    }

    static func makeRequest(_ input: ModelRequest, model: String, token: String, route: Route = .plan) throws -> URLRequest {
        let prompt = ActionPrompt.userText(for: input, coordinates: .points)
        var content = [["type": "input_text", "text": prompt]]
        if let jpeg = input.observation.jpeg {
            content.append(["type": "input_image", "image_url": "data:image/jpeg;base64," + jpeg.base64EncodedString()])
        }
        let message: [String: Any] = ["role": "user", "content": content]
        let body: [String: Any] = [
            "model": model, "stream": true, "store": false,
            "instructions": ActionPrompt.system(coordinates: .points), "input": [message]
        ]
        var request = route.request(path: "responses", token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    public func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { output in
            let task = Task {
                do {
                    let token = try await accessToken()
                    var selected = model
                    if selected.isEmpty {
                        let choices = try await Self.models(accessToken: token, route: route)
                        guard let first = choices.first else { throw ActionModelError.badReply("No ChatGPT models") }
                        selected = first
                    }
                    try Task.checkCancellation()
                    let post = try Self.makeRequest(request, model: selected, token: token, route: route)
                    let start = ContinuousClock.now
                    let (bytes, response) = try await Self.session.bytes(for: post)
                    try Self.validate(response)
                    try await Self.readEvents(bytes, start: start) { output.yield($0) }
                    output.finish()
                } catch {
                    output.finish(throwing: Task.isCancelled ? CancellationError() : error)
                }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }

    // A plan limit may fail the request after text arrives. Never execute partial instructions.
    static func readEvents<Bytes: AsyncSequence>(
        _ bytes: Bytes, start: ContinuousClock.Instant, emit: (ModelEvent) -> Void
    ) async throws where Bytes.Element == UInt8 {
        var decoder = ServerSentEventDecoder()
        var parser = ActionLineParser()
        var actions: [Action] = []
        var firstToken: Double?
        func elapsed() -> Double {
            let d = (ContinuousClock.now - start).components
            return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
        }
        for try await byte in bytes {
            guard let payload = decoder.push(byte) else { continue }
            try Task.checkCancellation()
            guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let type = event["type"] as? String else {
                throw ActionModelError.badReply("Invalid ChatGPT stream event")
            }
            let response = event["response"] as? [String: Any]
            switch type {
            case "response.output_text.delta":
                guard let delta = event["delta"] as? String else {
                    throw ActionModelError.badReply("Missing ChatGPT output")
                }
                if firstToken == nil { firstToken = elapsed() }
                actions += parser.feed(delta)
            case "response.completed":
                actions += parser.finish()
                guard !actions.isEmpty else { throw ActionModelError.badReply("No actions in ChatGPT reply") }
                let usage = response?["usage"] as? [String: Any]
                let total = elapsed()
                for action in actions { emit(.action(action)) }
                emit(.finished(ModelTiming(
                    firstTokenMs: firstToken ?? total, firstActionMs: total, totalMs: total,
                    promptTokens: usage?["input_tokens"] as? Int ?? 0,
                    completionTokens: usage?["output_tokens"] as? Int ?? 0
                )))
                return
            case "response.failed", "error":
                let failure = response?["error"] as? [String: Any] ?? event
                switch failure["code"] as? String {
                case "subscription_sharing_usage_limit_exceeded":
                    throw ActionModelError.rateLimited(retryAfter: nil, message: "ChatGPT plan limit reached. Wait for reset or switch providers.")
                case "subscription_sharing_usage_unavailable":
                    throw ActionModelError.network("ChatGPT plan usage unavailable. Check workspace access or switch providers.")
                default: throw ActionModelError.network("ChatGPT could not complete the request.")
                }
            case "response.incomplete": throw ActionModelError.badReply("Incomplete ChatGPT reply")
            default: continue
            }
        }
        try Task.checkCancellation()
        throw ActionModelError.badReply("ChatGPT stream ended before completion")
    }
}
