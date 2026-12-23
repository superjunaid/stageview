import XCTest
import StageViewAgent
@testable import StageView

/// A studio that writes down what it was asked to do.
@MainActor
final class FakeStudio: StudioControl {
    var calls: [String] = []
    var refuse: String?
    var scriptList = [
        ScriptListing(id: "/s/intro.md", title: "Welcome", folder: "", words: 120, minutes: 1, takes: 0, open: false),
        ScriptListing(id: "/s/lesson-1.md", title: "Lesson 1: Lighting", folder: "Course", words: 400, minutes: 3, takes: 2, open: true),
        ScriptListing(id: "/s/lesson-2.md", title: "Lesson 2: Sound", folder: "Course", words: 380, minutes: 3, takes: 0, open: false),
    ]
    var backgroundList = [
        BackgroundListing(id: UUID().uuidString, name: "Capitol at Night", file: "capitol", kind: "image", live: false),
        BackgroundListing(id: UUID().uuidString, name: "Office", file: "office-wide", kind: "video", live: true),
        BackgroundListing(id: UUID().uuidString, name: "Office Close", file: "office-close", kind: "image", live: false),
    ]
    var showList = [PodGlueShow(id: "show-1", name: "The Studio Show", thumbnailUrl: nil),
                    PodGlueShow(id: "show-2", name: "Builders", thumbnailUrl: nil)]
    var episodeList = [
        PodGlueEpisodeSummary(id: "ep-1", title: "Lighting on a Budget", seasonNumber: 1, episodeNumber: 4, stage: "pre_production", guestId: nil),
        PodGlueEpisodeSummary(id: "ep-2", title: "Microphones 101", seasonNumber: nil, episodeNumber: 5, stage: "idea", guestId: nil),
    ]

    private func act(_ call: String) throws {
        calls.append(call)
        if let refuse { throw StudioRefusal(refuse) }
    }

    func status() -> StudioStatus { .sample }
    func setMode(_ mode: ShowController.Mode) { calls.append("setMode(\(mode.rawValue))") }
    func startRecording() throws -> String? { try act("startRecording"); return nil }
    func stopRecording() throws -> String? { try act("stopRecording"); return nil }
    func setRecordingPaused(_ paused: Bool) throws { try act("setRecordingPaused(\(paused))") }
    func continueLastTake() throws { try act("continueLastTake") }
    func starBestTake() throws { try act("starBestTake") }
    var coverList = [
        TakeCoverListing(script: "Lesson 1: Lighting", take: "Lesson 1 2026-01-02 at 10.00.00.mov", recorded: "2026-01-02T10:00:00Z",
                         cover: "/Finished/Lesson 1 - Lighting (Cover).jpg", time: 12.4, score: 0.81, source: "isoCamera",
                         sourceFile: "Lesson 1 2026-01-02 at 10.00.00 ISO Camera.mov", note: "From the ISO camera."),
        TakeCoverListing(script: "Welcome", take: "Welcome 2026-01-01 at 09.00.00.mov", recorded: "2026-01-01T09:00:00Z",
                         cover: nil, time: nil, score: nil, source: "program",
                         sourceFile: "Welcome 2026-01-01 at 09.00.00.mov", note: "No cover: No face of the presenter was found in the take."),
    ]
    func takeCovers() throws -> [TakeCoverListing] { coverList }
    var cleanupList = [
        TakeCleanupListing(script: "Lesson 1: Lighting", take: "Lesson 1 2026-01-02 at 10.00.00.mov", recorded: "2026-01-02T10:00:00Z",
                           summary: "Found 1 mistake, 4.2 s shorter", reviewed: false, automatic: true, finishedCuts: 1,
                           note: nil, cuts: [
                               .init(start: 65.2, end: 69.4, kind: "retake", reason: "Repeated line: kept your second read",
                                     confidence: 0.9, removed: "Light comes from the window", cut: true),
                               .init(start: 80, end: 82.5, kind: "offScript", reason: "Not in the script",
                                     confidence: 0.45, removed: "that's right", cut: false),
                           ]),
    ]
    func takeCleanups() throws -> [TakeCleanupListing] { cleanupList }
    var trailerList = [
        TakeTrailerListing(script: "Lesson 1: Lighting", take: "Lesson 1 2026-01-02 at 10.00.00.mov", recorded: "2026-01-02T10:00:00Z",
                           title: "Light Before Gear", titleFromModel: true, length: 30, total: 29.4, endCardText: "",
                           music: nil, warnings: [], made: [], bites: [
                               .init(role: "hook", start: 12.5, end: 17.9, text: "Most people buy gear before they learn light.",
                                     alternatives: 2),
                               .init(role: "point", start: 65, end: 73.2, text: "A window does more than any lamp you can buy.",
                                     alternatives: 0),
                           ]),
    ]
    func takeTrailers() throws -> [TakeTrailerListing] { trailerList }
    func scripts() throws -> [ScriptListing] { scriptList }
    func loadScript(id: String) throws { try act("loadScript(\(id))") }
    func rehearse(_ running: Bool) throws { try act("rehearse(\(running))") }
    func restartScript() throws { try act("restartScript") }
    func setPrompterShown(_ shown: Bool) throws -> String? { try act("setPrompterShown(\(shown))"); return nil }
    func setClickThrough(_ on: Bool) throws { try act("setClickThrough(\(on))") }
    func backgrounds() -> [BackgroundListing] { backgroundList }
    func goLive(id: String) throws { try act("goLive(\(id))") }
    func stepBackground(_ delta: Int) throws { try act("stepBackground(\(delta))") }
    func setBlackout(_ on: Bool) { calls.append("setBlackout(\(on))") }
    func clearBackdrop() { calls.append("clearBackdrop") }
    func stepSlide(_ delta: Int) throws { try act("stepSlide(\(delta))") }
    func setLook(_ preset: LookPreset?) throws { try act("setLook(\(preset?.rawValue ?? "off"))") }
    func setLowerThird(title: String?, subtitle: String?, visible: Bool) {
        calls.append("setLowerThird(\(title ?? "-"), \(subtitle ?? "-"), \(visible))")
    }
    func overlays(_ command: WebOverlayCommand) throws {
        switch command {
        case .one(let name, let request): try act("overlay(\(name), \(request.rawValue))")
        case .all(let request): try act("overlays(\(request.rawValue))")
        }
    }
    func requirePodGlue() throws { if let refuse { throw StudioRefusal(refuse) } }
    var chosenShowID: String? = "show-1"
    func shows() async throws -> [PodGlueShow] { showList }
    func episodes(show: String, stage: String?, query: String?) async throws -> [PodGlueEpisodeSummary] {
        calls.append("episodes(\(show), \(stage ?? "-"), \(query ?? "-"))")
        return episodeList.filter { query == nil || $0.title.localizedCaseInsensitiveContains(query!) }
    }
    func episode(id: String) async throws -> PodGlueEpisode {
        calls.append("episode(\(id))")
        throw PodGlueError.api(status: 404, code: "not_found", message: "No such episode")
    }
    func openEpisode(_ summary: PodGlueEpisodeSummary) async throws -> String? {
        try act("openEpisode(\(summary.id))")
        return nil
    }
    func sendLastTake() throws -> String { try act("sendLastTake"); return "Lighting on a Budget" }
}

extension StudioStatus {
    static let sample = StudioStatus(
        mode: "record",
        backdrop: .init(state: "live", live: "Office", liveID: nil, kind: "video", blackout: false),
        recording: .init(recording: true, paused: false, countdown: nil, elapsedSeconds: 83, elapsed: "0:01:23",
                         lastTake: nil, lastTakeStarred: false, canContinueLastTake: false),
        prompter: .init(script: "Lesson 1: Lighting", scriptID: "/s/lesson-1.md", source: "folder", running: true,
                        position: 100, words: 400, percent: 25, shown: true, clickThrough: false, following: "voice"),
        slides: nil,
        look: .init(on: true, look: "broadcast"),
        lowerThird: .init(visible: true, title: "Sam Rivera", subtitle: "Host"),
        webOverlays: .init(on: true, items: [.init(name: "VOCA", enabled: true, showing: true, status: "live")]),
        signal: .init(level: "good", dot: "green", summary: "Good", detail: nil, camera: "Test Camera"),
        podglue: .init(available: true, signedIn: true, episode: nil, lastTakeSendable: false, send: nil))
}

@MainActor
final class AgentToolRunnerTests: XCTestCase {
    var studio: FakeStudio!
    var runner: AgentToolRunner!

    override func setUp() async throws {
        studio = FakeStudio()
        runner = AgentToolRunner(studio: studio)
    }

    @discardableResult
    func run(_ tool: String, _ arguments: JSONValue = [:]) async -> AgentReply {
        await runner.run(AgentCall(tool: tool, arguments: arguments))
    }

    func testEachToolCallsItsAction() async {
        let lighting = "/s/lesson-1.md"
        let capitol = studio.backgroundList[0].id
        let cases: [(String, JSONValue, String)] = [
            ("set_mode", ["mode": "backdrop"], "setMode(backdrop)"),
            ("start_recording", [:], "startRecording"),
            ("stop_recording", [:], "stopRecording"),
            ("pause_recording", [:], "setRecordingPaused(true)"),
            ("resume_recording", [:], "setRecordingPaused(false)"),
            ("continue_last_take", [:], "continueLastTake"),
            ("star_best_take", [:], "starBestTake"),
            ("load_script", ["script": "lighting"], "loadScript(\(lighting))"),
            ("rehearse", ["action": "start"], "rehearse(true)"),
            ("rehearse", ["action": "pause"], "rehearse(false)"),
            ("restart_script", [:], "restartScript"),
            ("show_prompter", [:], "setPrompterShown(true)"),
            ("hide_prompter", [:], "setPrompterShown(false)"),
            ("set_prompter_click_through", ["on": true], "setClickThrough(true)"),
            ("go_live", ["background": "capitol"], "goLive(\(capitol))"),
            ("next_background", [:], "stepBackground(1)"),
            ("previous_background", [:], "stepBackground(-1)"),
            ("blackout", ["on": true], "setBlackout(true)"),
            ("blackout", ["on": false], "setBlackout(false)"),
            ("clear_backdrop", [:], "clearBackdrop"),
            ("next_slide", [:], "stepSlide(1)"),
            ("previous_slide", [:], "stepSlide(-1)"),
            ("set_look", ["look": "warm_studio"], "setLook(warmStudio)"),
            ("set_look", ["look": "broadcast"], "setLook(broadcast)"),
            ("set_look", ["look": "off"], "setLook(off)"),
            ("show_lower_third", ["title": "Sam Rivera", "subtitle": "Host"], "setLowerThird(Sam Rivera, Host, true)"),
            ("show_lower_third", [:], "setLowerThird(-, -, true)"),
            ("hide_lower_third", [:], "setLowerThird(-, -, false)"),
            ("set_overlay", ["name": "VOCA", "on": true], "overlay(VOCA, on)"),
            ("set_overlay", ["name": "VOCA", "on": false], "overlay(VOCA, off)"),
            ("set_all_overlays", ["on": false], "overlays(off)"),
            ("send_take_to_podglue", ["confirm": true], "sendLastTake"),
        ]
        for (tool, arguments, expected) in cases {
            studio.calls = []
            let reply = await run(tool, arguments)
            XCTAssertTrue(reply.ok, "\(tool): \(reply.text)")
            XCTAssertEqual(studio.calls, [expected], tool)
            XCTAssertNotNil(reply.data?["recording"], "\(tool) returns the status")
        }
    }

    func testEveryCatalogToolIsHandled() async {
        for tool in AgentCatalog.tools {
            let reply = await run(tool.name, [:])
            XCTAssertFalse(reply.text.contains("doesn't have a tool"), tool.name)
        }
    }

    func testStatus() async {
        let reply = await run("get_status")
        XCTAssertTrue(reply.ok)
        XCTAssertTrue(reply.text.contains("Recording: recording, 0:01:23."), reply.text)
        XCTAssertTrue(reply.text.contains("Lesson 1: Lighting"), reply.text)
        XCTAssertTrue(reply.text.contains("Camera signal: green"), reply.text)
        XCTAssertEqual(reply.data?["prompter"]?["percent"], 25)
        XCTAssertEqual(reply.data?["signal"]?["dot"], "green")
        XCTAssertEqual(reply.data?["lowerThird"]?["title"], "Sam Rivera")
        XCTAssertTrue(studio.calls.isEmpty, "get_status changes nothing")
    }

    func testListsAreReadOnly() async {
        let scripts = await run("list_scripts")
        XCTAssertEqual(scripts.data?["scripts"]?.arrayValue?.count, 3)
        XCTAssertTrue(scripts.text.contains("[id: /s/lesson-2.md]"))
        let backgrounds = await run("list_backgrounds")
        XCTAssertEqual(backgrounds.data?["backgrounds"]?.arrayValue?.count, 3)
        XCTAssertTrue(studio.calls.isEmpty)
    }

    func testTakeCover() async {
        let latest = await run("get_take_cover")
        XCTAssertTrue(latest.ok, latest.text)
        XCTAssertTrue(latest.text.contains("(Cover).jpg") && latest.text.contains("12.40 s"), latest.text)
        XCTAssertEqual(latest.data?["source"], "isoCamera")
        XCTAssertEqual(latest.data?["score"], .double(0.81))

        let named = await run("get_take_cover", ["take": "welcome"])
        XCTAssertTrue(named.ok, named.text)
        XCTAssertTrue(named.text.contains("no cover") && named.text.contains("No face"), named.text)
        XCTAssertTrue(studio.calls.isEmpty, "get_take_cover changes nothing")

        studio.coverList = []
        let none = await run("get_take_cover")
        XCTAssertFalse(none.ok)
    }

    func testTakeCleanup() async {
        let latest = await run("get_take_cleanup")
        XCTAssertTrue(latest.ok, latest.text)
        XCTAssertTrue(latest.text.contains("finished with 1 cut"), latest.text)
        XCTAssertTrue(latest.text.contains("1:05 retake (4.2 s, cut): \"Light comes from the window\""), latest.text)
        XCTAssertTrue(latest.text.contains("(2.5 s, kept)"), latest.text)
        XCTAssertEqual(latest.data?["cuts"]?.arrayValue?.count, 2)
        let named = await run("get_take_cleanup", ["take": "lighting"])
        XCTAssertTrue(named.ok, named.text)
        XCTAssertTrue(studio.calls.isEmpty, "get_take_cleanup changes nothing")

        studio.cleanupList = []
        let none = await run("get_take_cleanup")
        XCTAssertFalse(none.ok)
        XCTAssertTrue(none.text.contains("No take has been cleaned up yet"), none.text)
    }

    func testTakeTrailerPlan() async {
        let latest = await run("get_take_trailer_plan")
        XCTAssertTrue(latest.ok, latest.text)
        XCTAssertTrue(latest.text.contains("\"Light Before Gear\" (title from the on-device model), 2 bites, 29.4 s of a 30 s trailer"), latest.text)
        XCTAssertTrue(latest.text.contains("hook 0:12 (5.4 s): \"Most people buy gear before they learn light.\" [2 other moments]"), latest.text)
        XCTAssertTrue(latest.text.contains("Not made yet."), latest.text)
        XCTAssertEqual(latest.data?["bites"]?.arrayValue?.count, 2)
        let named = await run("get_take_trailer_plan", ["take": "lighting"])
        XCTAssertTrue(named.ok, named.text)
        XCTAssertTrue(studio.calls.isEmpty, "get_take_trailer_plan changes nothing")

        studio.trailerList = []
        let none = await run("get_take_trailer_plan")
        XCTAssertFalse(none.ok)
        XCTAssertTrue(none.text.contains("No take has a trailer yet"), none.text)
    }

    func testSendTakeRefusesWithoutConfirm() async {
        let reply = await run("send_take_to_podglue", ["confirm": false])
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(reply.text.contains("confirm: true"), reply.text)
        XCTAssertTrue(studio.calls.isEmpty, "nothing was sent")

        let missing = await run("send_take_to_podglue")
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(studio.calls.isEmpty)
    }

    func testAmbiguousScriptListsCandidates() async {
        let reply = await run("load_script", ["script": "lesson"])
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(reply.text.contains("Lesson 1: Lighting") && reply.text.contains("Lesson 2: Sound"), reply.text)
        XCTAssertEqual(reply.data?["candidates"]?.arrayValue?.count, 2)
        XCTAssertTrue(studio.calls.isEmpty, "nothing loaded on a guess")
    }

    func testBackgroundMatching() async {
        // "office" is both "Office" (exact) and "Office Close": the exact name wins.
        await run("go_live", ["background": "office"])
        XCTAssertEqual(studio.calls, ["goLive(\(studio.backgroundList[1].id))"])
        studio.calls = []
        await run("go_live", ["background": "capital at nigth"])
        XCTAssertEqual(studio.calls, ["goLive(\(studio.backgroundList[0].id))"], "typos are forgiven")
        studio.calls = []
        let none = await run("go_live", ["background": "beach"])
        XCTAssertFalse(none.ok)
        XCTAssertTrue(none.text.contains("No background matches"), none.text)
        XCTAssertTrue(studio.calls.isEmpty)
    }

    func testRefusalsComeBackAsFailures() async {
        studio.refuse = "Nothing is recording."
        let reply = await run("pause_recording")
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.text, "Nothing is recording.")
        XCTAssertNotNil(reply.data?["recording"], "with the status, so the agent can see why")
    }

    func testInvalidArgumentsNeverReachTheStudio() async {
        let reply = await run("set_mode", ["mode": "karaoke"])
        XCTAssertFalse(reply.ok)
        let unknown = await run("erase_everything")
        XCTAssertFalse(unknown.ok)
        XCTAssertTrue(studio.calls.isEmpty)
    }

    func testEpisodes() async {
        let list = await run("list_episodes", ["stage": "idea"])
        XCTAssertTrue(list.ok, list.text)
        XCTAssertEqual(studio.calls, ["episodes(show-1, idea, -)"])
        XCTAssertTrue(list.text.contains("S1 E4 Lighting on a Budget (Pre-Production) [id: ep-1]"), list.text)

        studio.calls = []
        let other = await run("list_episodes", ["show": "builders"])
        XCTAssertEqual(studio.calls, ["episodes(show-2, -, -)"], other.text)

        studio.calls = []
        let load = await run("load_episode_script", ["episode": "microphones"])
        XCTAssertTrue(load.ok, load.text)
        XCTAssertEqual(studio.calls, ["episodes(show-1, -, microphones)", "openEpisode(ep-2)"])

        studio.calls = []
        let byID = await run("load_episode_script", ["episode": "ep-1"])
        XCTAssertTrue(byID.ok, byID.text)
        XCTAssertEqual(studio.calls.last, "openEpisode(ep-1)")
    }

    func testPodGlueSignedOut() async {
        studio.refuse = "StageView isn't signed in to PodGlue."
        let reply = await run("list_episodes")
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.text, "StageView isn't signed in to PodGlue.")
    }
}

final class AgentSetupTests: XCTestCase {
    func testHelperPath() {
        XCTAssertEqual(AgentSetupSnippets.helperURL(bundle: URL(fileURLWithPath: "/Applications/StageView.app"), executable: nil).path,
                       "/Applications/StageView.app/Contents/MacOS/stageview-mcp")
        XCTAssertEqual(AgentSetupSnippets.helperURL(bundle: URL(fileURLWithPath: "/src/.build/debug"),
                                                    executable: URL(fileURLWithPath: "/src/.build/debug/StageView")).path,
                       "/src/.build/debug/stageview-mcp")
    }

    func testClaudeDesktopConfig() throws {
        let text = AgentSetupSnippets.claudeDesktopConfig(helper: "/Applications/StageView.app/Contents/MacOS/stageview-mcp")
        let json = try JSONValue.decode(Data(text.utf8))
        XCTAssertEqual(json["mcpServers"]?["stageview"]?["command"], "/Applications/StageView.app/Contents/MacOS/stageview-mcp")
        XCTAssertFalse(text.contains("\\/"), "paths aren't escaped")
        XCTAssertFalse(text.lowercased().contains("key"), "no key in the config: the helper reads it")
    }

    func testClaudeCodeCommand() {
        XCTAssertEqual(AgentSetupSnippets.claudeCodeCommand(helper: "/Applications/StageView.app/Contents/MacOS/stageview-mcp"),
                       "claude mcp add stageview -- /Applications/StageView.app/Contents/MacOS/stageview-mcp")
        XCTAssertEqual(AgentSetupSnippets.claudeCodeCommand(helper: "/Volumes/My Apps/StageView.app/Contents/MacOS/stageview-mcp"),
                       "claude mcp add stageview -- '/Volumes/My Apps/StageView.app/Contents/MacOS/stageview-mcp'")
        XCTAssertEqual(AgentSetupSnippets.shellQuoted("it's"), "'it'\\''s'")
    }
}
