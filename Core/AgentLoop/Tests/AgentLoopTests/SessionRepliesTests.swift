import XCTest
import StardiveProtocol
@testable import AgentLoop

final class SessionRepliesTests: XCTestCase {
    func testAnswerSurvivesListeningAndDoesNotDuplicate() {
        var replies = SessionReplies()
        XCTAssertNil(replies.receive(.acting(.say(text: "56"), detail: "56")))
        XCTAssertEqual(replies.receive(.done("56"))?.title, "Answer")
        XCTAssertNil(replies.receive(.listening))
        XCTAssertEqual(replies.items.map(\.text), ["56"])
        XCTAssertNil(replies.receive(.halted("Cancelled", detail: "Do not send")))
        XCTAssertEqual(replies.items.count, 1)
    }

    func testFailureAndResultRemainSeparateAndBounded() {
        var replies = SessionReplies()
        for i in 1...25 { replies.receive(.done(String(i))) }
        XCTAssertEqual(replies.receive(.failed(.phone("Restart iCTRL")))?.failed, true)
        replies.receive(.listening)
        XCTAssertEqual(replies.items.count, 20)
        XCTAssertEqual(replies.items[0].text, "Restart iCTRL")
        XCTAssertEqual(replies.items[1].title, "Result")
        XCTAssertEqual(replies.items[1].text, "25")
    }
}
