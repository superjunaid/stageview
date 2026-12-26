import XCTest
@testable import StageView

/// Editing a PodGlue script and saving it back.
final class PodGlueScriptSaveTests: PodGlueEpisodeTestCase {
    private func edit(_ text: String = "Hello there.") async throws -> PodGlueScriptDraft {
        try await open()
        studio.editScript()
        let draft = try XCTUnwrap(studio.scriptDraft)
        draft.parts[0].text = text
        return draft
    }

    private var saves: [MockHTTP.Seen] { requests("PUT", "/script") }

    func testSavesWithTheVersionAndTheSameStructure() async throws {
        let draft = try await edit()
        await studio.save(draft)?.value
        let save = try XCTUnwrap(saves.first)
        XCTAssertEqual(save.path, "\(apiPrefix)/episodes/e1/script")
        XCTAssertEqual(save.json["version"] as? String, "r1:1")
        XCTAssertNil(save.json["title"], "a script without a title of its own keeps going by the episode's")
        var expected = FakeEpisode.sections
        expected[0]["blocks"] = [["tone": "script", "text": "Hello there."]]
        XCTAssertEqual(save.json["sections"] as? NSArray, expected as NSArray, "sections, tones and cues are untouched")

        XCTAssertNil(studio.scriptDraft, "closed once it's saved")
        XCTAssertEqual(studio.episodeScript?.version, "r1:2")
        XCTAssertEqual(library.script?.spoken.prefix(2), ["hello", "there"])
        XCTAssertEqual(library.external?.id, "podglue:episode:e1")
        XCTAssertEqual(library.recordingName, "First Light")
    }

    func testAScriptsOwnTitleGoesBack() async throws {
        server.script?["title"] = "Working title"
        let draft = try await edit()
        await studio.save(draft)?.value
        XCTAssertEqual(saves.first?.json["title"] as? String, "Working title")
    }

    func testANewScriptSaysNew() async throws {
        server.script = nil
        let draft = try await edit("First words.")
        XCTAssertTrue(draft.isNew)
        await studio.save(draft)?.value
        XCTAssertEqual(saves.first?.json["version"] as? String, "new")
        XCTAssertEqual(library.script?.spoken, ["first", "words"])
        XCTAssertNil(studio.episodeMessage)
    }

    func testChangedInPodGlueShowsBothAndKeepMineSavesOverIt() async throws {
        let draft = try await edit("Mine.")
        server.scriptVersion = 7
        server.script?["sections"] = [["title": "", "blocks": [["tone": "script", "text": "Theirs."]]]]
        await studio.save(draft)?.value
        XCTAssertEqual(draft.conflict?.current?.sections.first?.blocks.first?.text, "Theirs.")
        XCTAssertTrue(studio.scriptDraft === draft)
        XCTAssertEqual(draft.parts[0].text, "Mine.")

        // Going back to editing doesn't lose the question: the next save asks again.
        draft.conflict = nil
        await studio.save(draft)?.value
        XCTAssertNotNil(draft.conflict)

        await studio.keepMine(draft)?.value
        XCTAssertEqual(saves.last?.json["version"] as? String, "r1:7")
        XCTAssertNil(studio.scriptDraft)
        XCTAssertEqual(library.script?.spoken.first, "mine")
    }

    func testChangedInPodGlueUseTheirs() async throws {
        let draft = try await edit("Mine.")
        server.scriptVersion = 7
        server.script?["sections"] = [["title": "", "blocks": [["tone": "script", "text": "Theirs."]]]]
        await studio.save(draft)?.value
        studio.usePodGlues(draft)
        XCTAssertNil(studio.scriptDraft)
        XCTAssertEqual(saves.count, 1, "nothing written")
        XCTAssertEqual(library.script?.spoken, ["theirs"])
        XCTAssertEqual(studio.episodeScript?.version, "r1:7")
    }

    func testARemovedScriptCanBeSavedAsNew() async throws {
        let draft = try await edit("Mine.")
        server.script = nil
        await studio.save(draft)?.value
        XCTAssertEqual(draft.conflict, .init(current: nil))
        await studio.keepMine(draft)?.value
        XCTAssertEqual(saves.last?.json["version"] as? String, "new")
        XCTAssertNil(studio.scriptDraft)
    }

    func testAFailedSaveKeepsTheDraft() async throws {
        let draft = try await edit("Precious words.")
        server.saveStatus = 500
        await studio.save(draft)?.value
        XCTAssertTrue(studio.scriptDraft === draft)
        XCTAssertEqual(draft.parts[0].text, "Precious words.")
        XCTAssertTrue(draft.error?.contains("kept here") == true)
        XCTAssertFalse(draft.saving)
        // Signed out meanwhile: still there, and nothing is asked.
        let asked = MockHTTP.requests.count
        studio.signOut()
        XCTAssertNil(studio.save(draft))
        XCTAssertTrue(studio.scriptDraft === draft)
        XCTAssertEqual(MockHTTP.requests.count, asked)
    }

    func testALostReplyIsNotAConflict() async throws {
        let draft = try await edit()
        server.loseSaveReply = true
        await studio.save(draft)?.value
        XCTAssertNotNil(draft.error)
        await studio.save(draft)?.value
        XCTAssertNil(draft.conflict, "PodGlue already has these words")
        XCTAssertNil(studio.scriptDraft)
    }

    func testNotWhileRecording() async throws {
        try await open()
        studio.recordingInProgress = { true }
        studio.editScript()
        XCTAssertNil(studio.scriptDraft)

        // A recording started (from the remote, say) with the editor open: the save waits.
        studio.recordingInProgress = { false }
        studio.editScript()
        let draft = try XCTUnwrap(studio.scriptDraft)
        draft.parts[0].text = "Later."
        studio.recordingInProgress = { true }
        XCTAssertNil(studio.save(draft))
        XCTAssertEqual(draft.error, PodGlueStudio.readingMessage)
        XCTAssertTrue(saves.isEmpty)
    }

    func testAnEditSavedAsARecordingStartsWaitsForItToEnd() async throws {
        let draft = try await edit("Changed.")
        let task = studio.save(draft)
        studio.recordingInProgress = { true }
        await task?.value
        XCTAssertEqual(library.script?.spoken.first, "hello", "the script being read doesn't change")
        studio.recordingInProgress = { false }
        studio.recordingFinished(file: nil, duration: 1)
        XCTAssertEqual(library.script?.spoken.first, "changed")
    }

    func testClosingAsksOnlyWhenSomethingWasTyped() async throws {
        try await open()
        studio.editScript()
        studio.closeEditor(try XCTUnwrap(studio.scriptDraft))
        XCTAssertNil(studio.scriptDraft)
        studio.editScript()
        let draft = try XCTUnwrap(studio.scriptDraft)
        draft.addText()
        draft.parts[draft.parts.count - 1].text = "And one more thing."
        studio.closeEditor(draft)
        XCTAssertTrue(draft.askingToDiscard)
        XCTAssertTrue(studio.scriptDraft === draft)
        studio.closeEditor(draft, discard: true)
        XCTAssertNil(studio.scriptDraft)
    }

    func testEditingFromTheListOpensTheEpisodeFirst() async throws {
        studio.editScript(of: PodGlueEpisodeSummary(id: "e1", title: "First Light", seasonNumber: nil, episodeNumber: nil,
                                                    stage: "recorded", guestId: nil))
        try await waitUntil("editor") { studio.scriptDraft != nil }
        XCTAssertEqual(studio.openEpisodeID, "e1")
    }

    func testAnUnversionedScriptIsNotEdited() throws {
        let episode = PodGlueEpisode(id: "e", title: "T", stage: "idea", guestId: nil, showId: "s")
        XCTAssertNil(PodGlueScriptDraft(episode: episode, script: .init(title: "T", source: "blueprint", sections: [])))
    }

    func testComparisonMarksWhatDiffers() {
        let mine = ScriptComparison.lines([.init(title: "Open", blocks: [.init(tone: .script, text: "Same.\nMine.")])])
        let theirs = ScriptComparison.lines([.init(title: "Open", blocks: [.init(tone: .script, text: "Same.\nTheirs."),
                                                                         .init(tone: .reference, cue: "Note", text: "New")])])
        XCTAssertEqual(ScriptComparison.changed(mine, against: theirs), [2])
        XCTAssertEqual(ScriptComparison.changed(theirs, against: mine), [2, 3, 4])
    }
}
