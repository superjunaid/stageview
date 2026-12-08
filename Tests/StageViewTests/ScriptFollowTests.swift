import XCTest
@testable import StageView

final class ScriptFollowTests: XCTestCase {
    private let script = PrompterScript(
        markdown: "We tested the small microphone. We tested the large microphone. Closing words here now.",
        fallbackTitle: "t")

    func testEchoOfWhatWasJustReadDoesNotMove() {
        let cursor = script.advance(from: 0, heard: "we tested the small microphone").cursor
        XCTAssertEqual(cursor, 5)
        let echo = script.advance(from: cursor, heard: "we tested the small microphone")
        XCTAssertFalse(echo.matched, "a re-sent partial is the words just read, not the next sentence")
        XCTAssertEqual(echo.cursor, 5)
    }

    func testSimilarNewSentenceStillMoves() {
        let cursor = script.advance(from: 0, heard: "we tested the small microphone").cursor
        let next = script.advance(from: cursor, heard: "we tested the large microphone")
        XCTAssertTrue(next.matched, "one word different from the last sentence is new speech")
        XCTAssertEqual(next.cursor, 10)
    }
}
