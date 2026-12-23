import Foundation
import StardiveProtocol

/// In-memory results outlive the much shorter Live Activity status.
public struct SessionReplies {
    public struct Item: Identifiable, Equatable {
        public let id = UUID()
        public let title: String
        public let text: String
        public let failed: Bool
    }

    public private(set) var items: [Item] = []
    private var answer: String?

    public init() {}

    @discardableResult
    public mutating func receive(_ status: AgentStatus) -> Item? {
        let text = status.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status.phase {
        case .acting:
            if status.label == "Answering" { answer = text }
            return nil
        case .listening, .thinking:
            answer = nil
            return nil
        case .confirming:
            return nil
        case .done, .error:
            defer { answer = nil }
            guard !text.isEmpty, status.phase == .error || status.label == "Done" else { return nil }
            let failed = status.phase == .error
            let title = failed ? status.label : (answer == text ? "Answer" : "Result")
            let item = Item(title: title, text: text, failed: failed)
            items.insert(item, at: 0)
            if items.count > 20 { items.removeLast() }
            return item
        }
    }
}
