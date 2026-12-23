import XCTest
import StardiveProtocol
@testable import ActionModels

final class ChatGPTActionModelTests: XCTestCase {
    func testVisibleModelsInCatalogOrder() throws {
        let data = Data(#"{"models":[{"slug":"z","visibility":"list","display_name":"Zed"},{"slug":"hidden","visibility":"hide"},{"slug":"a","visibility":"list"}]}"#.utf8)
        let models = try ChatGPTActionModel.decodeCatalog(data)
        XCTAssertEqual(models.map(\.slug), ["z", "a"])
        XCTAssertEqual(models.map(\.displayName), ["Zed", "a"])
    }

    func testStreamingRequest() throws {
        let screen = Observation(jpeg: Data([1]), width: 320, height: 640, elements: [],
                                 appBundleID: "test", keyboardVisible: false)
        let request = try ChatGPTActionModel.makeRequest(.init(instruction: "Open Maps", observation: screen),
                                                          model: "example", token: "test-token")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("input_image"))
    }

    func testLegacyCodexRouting() throws {
        let route = ChatGPTActionModel.Route.codex(accountID: "test-account")
        let models = route.request(path: "models", token: "test")
        XCTAssertEqual(models.url?.host, "chatgpt.com")
        XCTAssertEqual(models.url?.path, "/backend-api/codex/models")
        XCTAssertEqual(models.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "test-account")
        let screen = Observation(jpeg: Data([1]), width: 320, height: 640, elements: [],
                                 appBundleID: "test", keyboardVisible: false)
        let post = try ChatGPTActionModel.makeRequest(.init(instruction: "Open Maps", observation: screen),
            model: "example", token: "test", route: route)
        XCTAssertEqual(post.url?.absoluteString, "https://chatgpt.com/backend-api/codex/responses")
        XCTAssertEqual(post.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        XCTAssertEqual(post.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "test-account")
        let plan = ChatGPTActionModel.Route.plan.request(path: "models", token: "other")
        XCTAssertEqual(plan.url?.host, "api.openai.com")
        XCTAssertNil(plan.value(forHTTPHeaderField: "ChatGPT-Account-Id"))
    }

    private let delta = #"data: {"type":"response.output_text.delta","delta":"tap 3\n"}"# + "\n\n"

    func testCompleted() async throws {
        let text = delta + #"data: {"type":"response.completed","response":{"usage":{"input_tokens":7,"output_tokens":2}}}"# + "\n\n"
        var events = [ModelEvent]()
        try await ChatGPTActionModel.readEvents(bytes(text), start: .now) { events.append($0) }
        XCTAssertEqual(events.count, 2)
        guard case .finished(let timing) = events.last else { return XCTFail("Missing timing") }
        XCTAssertEqual(timing.promptTokens, 7)
    }

    func testNoActionsOnInterruptedOrFailedStream() async throws {
        for end in ["", #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#, #"data: {"type":"response.incomplete"}"#] {
            do {
                try await ChatGPTActionModel.readEvents(bytes(delta + end + "\n\n"), start: .now) { _ in
                    XCTFail("Premature action")
                }
                XCTFail("Expected error")
            } catch is ActionModelError {}
        }
    }

    private func bytes(_ text: String) -> AsyncStream<UInt8> {
        AsyncStream { output in
            for byte in text.utf8 { output.yield(byte) }
            output.finish()
        }
    }
}
