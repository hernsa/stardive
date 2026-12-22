import XCTest
@testable import Stardive

final class ProviderKeyTests: XCTestCase {
    func testPlanAndAPIKeyAreSeparate() {
        XCTAssertNil(ActionBackend.chatGPT.keyProvider)
        XCTAssertNil(ActionBackend.chatGPT.configuration(apiKey: "test", model: "example"))
        XCTAssertEqual(ActionBackend.openAI.keyProvider, .openAI)
        XCTAssertEqual(ActionBackend.google.keyProvider, .google)
        XCTAssertEqual(ActionBackend.openRouter.keyProvider, .openRouter)
        XCTAssertEqual(ActionBackend(rawValue: "OpenAI"), .openAI)
        XCTAssertNotEqual(ActionBackend.chatGPT.rawValue, ActionBackend.openAI.rawValue)
    }

    func testKeyInput() {
        XCTAssertEqual(KeyProvider.cleaned("  example-key\n"), "example-key")
        for input in ["", " \n", "two words", "value\r\nHeader: other", "bad\u{0}key"] {
            XCTAssertNil(KeyProvider.cleaned(input))
        }
    }

    func testConnectionRequestsOnlySendTheKeyToItsProvider() {
        for (provider, endpoint) in [
            (KeyProvider.openRouter, "https://openrouter.ai/api/v1/key"),
            (.openAI, "https://api.openai.com/v1/models"),
            (.google, "https://generativelanguage.googleapis.com/v1beta/openai/models"),
            (.soniox, "https://api.soniox.com/v1/models")
        ] {
            let request = provider.request(key: "example-key")
            XCTAssertEqual(request.url?.absoluteString, endpoint)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer example-key")
        }
    }

    func testChecksRequireAnAuthenticatedProviderReply() {
        let router = Data(#"{"data":{"label":"example"}}"#.utf8)
        let speech = Data(#"{"models":[{"id":"stt"}]}"#.utf8)
        XCTAssertEqual(KeyProvider.openRouter.result(status: 200, data: router), .accepted)
        XCTAssertEqual(KeyProvider.soniox.result(status: 200, data: speech), .accepted)
        XCTAssertNotEqual(KeyProvider.openRouter.result(status: 200, data: speech), .accepted)
        XCTAssertNotEqual(KeyProvider.soniox.result(status: 200, data: router), .accepted)
        let models = Data(#"{"data":[{"id":"vision"}]}"#.utf8)
        XCTAssertEqual(KeyProvider.openAI.result(status: 200, data: models), .accepted)
        XCTAssertEqual(KeyProvider.google.result(status: 200, data: models), .accepted)
        XCTAssertNotEqual(KeyProvider.openAI.result(status: 200, data: router), .accepted)
        for provider in KeyProvider.allCases {
            XCTAssertNotEqual(provider.result(status: 200, data: Data("Login".utf8)), .accepted)
            for code in [301, 401, 403, 429, 500] {
                let result = provider.result(status: code, data: Data("sensitive response".utf8))
                XCTAssertNotEqual(result, .accepted)
                XCTAssertFalse(result.message.contains("sensitive"))
            }
        }
    }
}
