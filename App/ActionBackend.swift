import ActionModels
import Foundation

enum ActionBackend: String, CaseIterable {
    case chatGPT = "ChatGPT"
    case openRouter = "OpenRouter"
    case openAI = "OpenAI"
    case google = "Google Gemini"

    var title: String { self == .openAI ? "OpenAI API" : rawValue }

    var keyProvider: KeyProvider? {
        switch self {
        case .chatGPT: nil
        case .openRouter: .openRouter
        case .openAI: .openAI
        case .google: .google
        }
    }

    var baseURL: URL? {
        switch self {
        case .chatGPT, .openRouter: nil
        case .openAI: URL(string: "https://api.openai.com/v1")
        case .google: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")
        }
    }

    var defaultModel: String {
        switch self {
        case .chatGPT: "Automatic"
        case .openRouter: ""
        case .openAI: "gpt-6.1-terra"
        case .google: "gemini-3.5-flash-lite"
        }
    }

    func configuration(apiKey: String, model: String) -> ChatCompletionsActionModel.Configuration? {
        guard let baseURL else { return nil }
        let selected = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(
            endpoint: baseURL.appendingPathComponent("chat").appendingPathComponent("completions"),
            apiKey: apiKey,
            model: selected.isEmpty ? defaultModel : selected,
            extraBody: self == .openAI ? ["max_completion_tokens": 2000] : ["max_tokens": 2000],
            coordinates: self == .google ? .normalized1000 : .points
        )
    }
}
