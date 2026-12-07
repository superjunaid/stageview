import XCTest
@testable import StageView

final class PodGlueScriptTests: XCTestCase {
    private let episodeScript = PodGlueEpisodeScript(title: "Script title", source: "recording_script", sections: [
        .init(title: "Cold open", blocks: [
            .init(tone: .script, text: "Welcome back to the show."),
            .init(tone: .reference, cue: "Guest bio", text: "Ten years building community gardens.\nLives in Lisbon."),
        ]),
        .init(title: "", blocks: [
            .init(tone: .script, cue: "Look at camera two", text: "# not a heading\n> not a note\n\nSecond paragraph."),
        ]),
    ])

    func testMarkdownUsesHeadingsAndNotes() {
        let markdown = PodGlueScriptMapper.markdown(for: episodeScript, title: "First Light")
        XCTAssertEqual(markdown, """
        # First Light

        ## Cold open

        Welcome back to the show.

        > Guest bio
        > Ten years building community gardens.
        > Lives in Lisbon.

        > Look at camera two
        \\# not a heading
        \\> not a note

        Second paragraph.

        """)
    }

    func testOnlyScriptBlocksAreRead() {
        let script = PodGlueScriptMapper.prompterScript(for: episodeScript, title: "First Light")
        XCTAssertEqual(script.title, "First Light", "recordings are named after the episode")
        let spoken = script.spoken.joined(separator: " ")
        XCTAssertTrue(spoken.hasPrefix("welcome back to the show"), spoken)
        XCTAssertTrue(spoken.contains("not a heading"), spoken)
        XCTAssertTrue(spoken.contains("not a note"), spoken)
        XCTAssertTrue(spoken.hasSuffix("second paragraph"), spoken)
        for unread in ["first", "cold", "guest", "lisbon", "camera"] {
            XCTAssertFalse(spoken.contains(unread), "\(unread) is a note, not read")
        }
        let cueText = script.lines.filter(\.cue).map { $0.words.map { $0.runs.map(\.text).joined() }.joined(separator: " ") }
        XCTAssertEqual(cueText, ["First Light", "Cold open", "Guest bio", "Ten years building community gardens.", "Lives in Lisbon.", "Look at camera two"])
    }

    func testEpisodeScriptTitleIsTheFallback() {
        let script = PodGlueScriptMapper.prompterScript(for: episodeScript, title: "")
        XCTAssertEqual(script.title, "Script title")
    }

    func testDecodesContractShape() throws {
        let json = """
        {"title":"Pilot","source":"blueprint","sections":[{"title":"Intro","blocks":[{"tone":"script","text":"Hi."},{"tone":"reference","cue":"Note","text":"Smile"}]}]}
        """
        let script = try JSONDecoder().decode(PodGlueEpisodeScript.self, from: Data(json.utf8))
        XCTAssertEqual(script.source, "blueprint")
        XCTAssertEqual(script.sections[0].blocks[1], .init(tone: .reference, cue: "Note", text: "Smile"))
    }

    func testExternalScriptOpensInLibrary() {
        let library = ScriptLibrary()
        let external = ScriptLibrary.ExternalScript(id: PodGlueStudio.scriptID("e1"), title: "First Light: Part 1")
        library.open(external: external, script: PodGlueScriptMapper.prompterScript(for: episodeScript, title: external.title))
        XCTAssertEqual(library.currentScriptID, "podglue:episode:e1")
        XCTAssertNil(library.selectedID)
        XCTAssertEqual(library.recordingName, "First Light - Part 1")
        library.closeExternal()
        XCTAssertNil(library.script)
        XCTAssertNil(library.currentScriptID)
    }

    // MARK: Lower third

    private let guest = PodGlueGuestCard(id: "g1", name: "Maya Okafor", headline: "Founder, Northwind Labs", bio: nil, avatarUrl: nil)

    func testEmptyLowerThirdIsFilled() {
        let result = LowerThirdPrefill.apply(current: .init(title: "", subtitle: ""), previouslyFilled: nil, guest: guest)
        XCTAssertEqual(result, .init(title: "Maya Okafor", subtitle: "Founder, Northwind Labs"))
    }

    func testTypedTextIsKept() {
        let result = LowerThirdPrefill.apply(current: .init(title: "Sam Lee", subtitle: ""), previouslyFilled: nil, guest: guest)
        XCTAssertEqual(result, .init(title: "Sam Lee", subtitle: "Founder, Northwind Labs"))
    }

    func testPreviousGuestIsReplacedButEditsAreNot() {
        let before = LowerThirdPrefill.Text(title: "Old Guest", subtitle: "Old headline")
        let untouched = LowerThirdPrefill.apply(current: before, previouslyFilled: before, guest: guest)
        XCTAssertEqual(untouched, .init(title: "Maya Okafor", subtitle: "Founder, Northwind Labs"))

        let edited = LowerThirdPrefill.apply(current: .init(title: "Old Guest", subtitle: "Author"), previouslyFilled: before, guest: guest)
        XCTAssertEqual(edited, .init(title: "Maya Okafor", subtitle: "Author"))
    }

    func testGuestWithoutHeadlineLeavesSubtitleEmpty() {
        let noHeadline = PodGlueGuestCard(id: "g2", name: "Sara", headline: nil, bio: nil, avatarUrl: nil)
        let result = LowerThirdPrefill.apply(current: .init(title: "", subtitle: ""), previouslyFilled: nil, guest: noHeadline)
        XCTAssertEqual(result, .init(title: "Sara", subtitle: ""))
    }
}
