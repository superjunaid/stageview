import XCTest
@testable import StageView

/// A fake episode in PodGlue: its takes, which one is its video, its stage and transcription.
/// Replies have the server's shapes (api-v1 handlers episodeTakes.ts, takes.ts, guests.ts).
final class FakeEpisode {
    let lock = NSLock()
    var takes: [(id: String, kind: String, finished: Bool, variant: String?)] = [("t2", "video", false, nil), ("t1", "video", false, nil)]
    var inUse: String? = "t1"
    /// The episode has a video that isn't one of its takes.
    var otherVideo = false
    var stage = "recorded"
    var transcription = "none"
    var attachOutcome = "video_attached"
    var chooseConflict = false
    /// Progress answers for the take's status, in order; the last one repeats.
    var progress: [String] = ["ready"]
    var notStartedReason: String?
    /// Runs before the reply to the nth request for the takes, to change things meanwhile.
    var beforeTakes: ((Int) -> Void)?
    var stageStatus = 200
    /// The saved script: nil when the episode has none.
    var script: [String: Any]? = ["title": "First Light", "source": "recording_script", "sections": FakeEpisode.sections]
    var scriptVersion = 1
    /// Fails the next save with this status before anything is written.
    var saveStatus: Int?
    /// Writes the next save but loses the reply.
    var loseSaveReply = false
    var preset: Any = FakeEpisode.preset

    static let sections: [[String: Any]] = [
        ["title": "", "blocks": [["tone": "script", "text": "Hello."]]],
        ["title": "The garden", "blocks": [["tone": "script", "cue": "Ask", "text": "Where did it start?"],
                                           ["tone": "reference", "cue": "Draw out", "text": "The turning point"]]],
    ]

    /// What `finishingPreset.ts` serves.
    static let preset: [String: Any] = [
        "version": 1, "loudness": ["targetLufs": -14, "truePeakDb": -1.5, "podcastAudioLufs": -16], "highPass": ["cutoffHz": 80],
        "captions": ["wordsPerChunk": 3, "breakOnPauseSeconds": 0.4, "holdAfterSeconds": 0.25,
                     "font": ["weight": "heavy", "sizePx": 76], "color": "#FFFFFF", "outline": ["color": "#000000"],
                     "shadow": ["color": "#000000", "opacity": 0.6, "blurPx": 10], "maxWidthPx": 960, "maxLines": 2],
        "vertical": ["aspect": "9:16", "widthPx": 1080, "heightPx": 1920, "framing": "face_centered", "captionCenterYPx": 1480],
    ]

    func servedScript() -> [String: Any]? { script?.merging(["version": "r1:\(scriptVersion)"]) { $1 } }
    private var takesAsked = 0

    func take(_ id: String) -> [String: Any] {
        let take = takes.first { $0.id == id } ?? (id, "video", false, nil)
        return ["id": take.id, "episodeId": "e1", "kind": take.kind, "mediaUrl": "https://media.test/\(id).mov",
                "mimeType": "video/quicktime", "sizeBytes": 1000, "durationSeconds": 61.5, "source": "stageview",
                "createdAt": "2026-12-01T10:00:00.123456+00:00", "finished": take.finished,
                "variant": (take.variant as Any?) ?? NSNull(), "captionsFormat": NSNull(), "inUse": inUse == id]
    }

    func handle(_ seen: MockHTTP.Seen) throws -> MockHTTP.Reply {
        lock.lock(); defer { lock.unlock() }
        let path = seen.path.replacingOccurrences(of: apiPrefix, with: "")
        switch (seen.method, path) {
        case ("GET", "/episodes/e1"):
            return .json(["episode": ["id": "e1", "title": "First Light", "stage": stage, "guestId": "g1", "showId": "s1",
                                      "seasonNumber": 2, "episodeNumber": 5, "notes": "Ask about the garden.",
                                      "hasVideo": inUse != nil || otherVideo,
                                      "transcription": ["status": transcription, "error": NSNull()],
                                      "appUrl": "https://app.example.test/episodes/show/s2e5/episode-detail"]])
        case ("GET", "/episodes/e1/script"):
            guard let served = servedScript() else {
                return .json(["error": ["code": "script_not_found", "message": "This episode has no script or Blueprint yet."]], status: 404)
            }
            return .json(served)
        case ("PUT", "/episodes/e1/script"):
            if let status = saveStatus {
                saveStatus = nil
                return .json(["error": ["code": "internal_error", "message": "Something went wrong on our side."]], status: status)
            }
            guard seen.json["version"] as? String == (script == nil ? "new" : "r1:\(scriptVersion)") else {
                return .json(["error": ["currentScript": servedScript() ?? NSNull() as Any, "code": "script_changed",
                                        "message": "The script changed in PodGlue since you opened it."]], status: 409)
            }
            scriptVersion += 1
            script = ["title": seen.json["title"] ?? "First Light", "source": "recording_script", "sections": seen.json["sections"]!]
            if loseSaveReply {
                loseSaveReply = false
                throw URLError(.networkConnectionLost)
            }
            return .json(servedScript()!)
        case ("GET", "/finishing-preset"):
            return .json(preset)
        case ("GET", "/guests/g1"):
            return .json(["id": "g1", "name": "Maya Okafor", "headline": NSNull(), "bio": NSNull(), "avatarUrl": NSNull(),
                          "businessName": "Northwind Labs", "lowerThird": ["name": "Maya Okafor", "subtitle": "Northwind Labs"]])
        case ("GET", "/episodes/e1/takes"):
            takesAsked += 1
            beforeTakes?(takesAsked)
            return .json(["takes": takes.map { take($0.id) }])
        case ("GET", _) where path.hasPrefix("/episodes/e1/takes/"):
            let now = progress.count > 1 ? progress.removeFirst() : progress[0]
            return .json(["take": take(seen.url.lastPathComponent), "progress": now, "notStartedReason": (notStartedReason as Any?) ?? NSNull(),
                          "episode": ["id": "e1", "stage": stage, "transcription": ["status": "pending", "error": NSNull()],
                                      "appUrl": "https://app.example.test/episodes/show/s2e5/episode-detail"]])
        case ("POST", "/episodes/e1/choose-take"):
            if chooseConflict {
                return .json(["error": ["code": "episode_changed", "message": "The episode's video changed."]], status: 409)
            }
            inUse = seen.json["takeId"] as? String
            return .json(["take": take(inUse!), "outcome": "video_chosen", "stage": stage, "transcription": "queued"])
        case ("PATCH", "/episodes/e1/stage"):
            guard stageStatus == 200 else {
                return .json(["error": ["code": "refused", "message": "You are not allowed to change this episode."]], status: stageStatus)
            }
            stage = seen.json["stage"] as? String ?? stage
            return .json(["stage": stage])
        case ("POST", "/uploads"): return .json(["uploadId": "u1", "partSize": 100])
        case ("POST", "/uploads/u1/parts"): return .json(["parts": [["number": 1, "url": "https://storage.test/u1/1"]]])
        case ("PUT", "/u1/1"): return MockHTTP.Reply(status: 200, headers: ["ETag": "x"])
        case ("POST", "/uploads/u1/complete"): return .json(["mediaUrl": "https://media.test/t9.mov"])
        case ("POST", "/episodes/e1/takes"):
            let finished = seen.json["finished"] as? Bool ?? false
            takes.insert(("t9", "video", finished, seen.json["variant"] as? String), at: 0)
            if attachOutcome == "video_attached", !finished { inUse = "t9" }
            var reply = take("t9")
            reply["inUse"] = nil
            return .json(["take": reply, "stage": stage, "outcome": finished ? "finished_listed" : attachOutcome,
                          "transcription": "queued"])
        default:
            return .json(["error": ["code": "route_not_found", "message": "No route \(seen.method) \(path)"]], status: 404)
        }
    }
}

@MainActor
class PodGlueEpisodeTestCase: XCTestCase {
    var server: FakeEpisode!
    var studio: PodGlueStudio!
    var library: ScriptLibrary!
    var folder: URL!
    var defaults: UserDefaults!

    override func setUp() async throws {
        server = FakeEpisode()
        MockHTTP.reset { [server] in try server!.handle($0) }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("podglue-takes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = TestDefaults.fresh("podglue-episode")
        studio = makeStudio(signedIn: true)
        library = ScriptLibrary()
        studio.scripts = library
        studio.watchDelay = { _ in 0.01 }
        studio.lastTakeMovesStage = false
    }

    override func tearDown() async throws {
        studio.signOut()
        UserDefaults.standard.removeObject(forKey: "podglueLastTakeMoves")
        try? FileManager.default.removeItem(at: folder)
    }

    func makeStudio(signedIn: Bool) -> PodGlueStudio {
        let tokens = signedIn ? PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture) : nil
        return PodGlueStudio(config: testConfig, tokenStore: MemoryTokenStore(tokens), session: MockHTTP.session,
                             uploadStore: PodGlueUploadStore(url: folder.appendingPathComponent("uploads-\(UUID().uuidString).json")),
                             defaults: defaults)
    }

    func waitUntil(_ what: String = "", _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out \(what)", file: file, line: line)
    }

    func open() async throws {
        studio.open(PodGlueEpisodeSummary(id: "e1", title: "First Light", seasonNumber: 2, episodeNumber: 5,
                                          stage: server.stage, guestId: "g1"))
        try await waitUntil("opening") { studio.guest != nil && !studio.loadingTakes }
    }

    func record() throws -> URL {
        let file = folder.appendingPathComponent("First Light.mov")
        try Data(repeating: 1, count: 50).write(to: file)
        studio.recordingStarted()
        studio.recordingFinished(file: file, duration: 61.5)
        return file
    }

    func requests(_ method: String, _ suffix: String) -> [MockHTTP.Seen] {
        MockHTTP.requests.filter { $0.method == method && $0.path.hasSuffix(suffix) }
    }
}

final class PodGlueTakesTests: PodGlueEpisodeTestCase {
    // MARK: Calls and decoding

    func testTheNewCalls() async throws {
        let api = PodGlueAPI(config: testConfig, session: MockHTTP.session, tokens: FixedTokens())
        server.takes = [("t3", "video", true, "vertical"), ("t1", "video", false, nil), ("a1", "audio", false, nil)]
        let takes = try await api.takes(episode: "e1")
        XCTAssertEqual(takes.map(\.id), ["t3", "t1", "a1"])
        XCTAssertEqual(takes.map(\.inUse), [false, true, false])
        XCTAssertEqual(takes[0].variant, "vertical")
        XCTAssertEqual(takes[1].created, ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"))
        XCTAssertEqual(PodGlueTakeText.detail(takes[0]), "1:02 · Finished, vertical")
        XCTAssertEqual(PodGlueTakeText.detail(takes[2]), "1:02 · Audio")

        server.progress = ["not_started"]
        server.notStartedReason = "budget"
        let status = try await api.takeStatus(episode: "e1", take: "t1")
        XCTAssertEqual(status.progress, "not_started")
        XCTAssertEqual(status.notStartedReason, "budget")
        XCTAssertEqual(status.episode.transcription?.status, "pending")

        let chosen = try await api.chooseTake(episode: "e1", take: "t3")
        XCTAssertEqual(chosen.outcome, "video_chosen")
        XCTAssertEqual(MockHTTP.requests.map { "\($0.method) \($0.path.replacingOccurrences(of: apiPrefix, with: ""))" },
                       ["GET /episodes/e1/takes", "GET /episodes/e1/takes/t1", "POST /episodes/e1/choose-take"])
        XCTAssertEqual(MockHTTP.requests.last?.json as? [String: String], ["takeId": "t3"])
    }

    func testOlderShapesStillRead() throws {
        let take = try JSONDecoder().decode(PodGlueTake.self, from: Data(
            #"{"id":"t","kind":"video","durationSeconds":null,"createdAt":"2026-12-01T10:00:00Z"}"#.utf8))
        XCTAssertNil(take.inUse)
        XCTAssertNotNil(take.created)
        XCTAssertEqual(PodGlueTakeText.detail(take), "Raw take")
        let job = try JSONDecoder().decode(PodGlueUploadJob.self, from: Data("""
        {"id":"\(UUID().uuidString)","file":"file:///tmp/x.mov","episodeID":"e1","episodeTitle":"Pilot","size":5,
         "durationSeconds":1,"kind":"video","etags":{},"attached":false}
        """.utf8))
        XCTAssertNil(job.moveToPostProd)
        XCTAssertNil(job.takeID)
    }

    // MARK: The episode card

    func testOpeningShowsStageNotesTakesAndFillsTheLowerThird() async throws {
        var text = LowerThirdPrefill.Text(title: "", subtitle: "")
        studio.lowerThird = (get: { text }, set: { text = $0 })
        try await open()
        XCTAssertEqual(studio.episode?.notes, "Ask about the garden.")
        XCTAssertEqual(studio.episode?.stage, "recorded")
        XCTAssertEqual(studio.takes.map(\.id), ["t2", "t1"])
        // No headline: PodGlue's own lower third falls back to the business name.
        XCTAssertEqual(text, .init(title: "Maya Okafor", subtitle: "Northwind Labs"))

        text = .init(title: "Typed Name", subtitle: "Northwind Labs")
        try await open()
        XCTAssertEqual(text.title, "Typed Name", "typed text is never overwritten")
    }

    func testSignedOutAsksNothing() async throws {
        let signedOut = makeStudio(signedIn: false)
        MockHTTP.reset { _ in XCTFail("no request expected"); return .json([:]) }
        signedOut.start()
        signedOut.loadTakes()
        XCTAssertNil(signedOut.useAsEpisodeVideo(take: "t1", episode: "e1", title: "x"))
        let file = URL(fileURLWithPath: "/tmp/none.mov")
        signedOut.recordingAppeared(file)
        signedOut.watch(file)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(MockHTTP.requests.isEmpty)
    }

    // MARK: Choosing the episode's video

    func testFirstVideoNeedsNoQuestion() async throws {
        server.inUse = nil
        try await open()
        await studio.useAsEpisodeVideo(take: "t2", episode: "e1", title: "First Light")?.value
        XCTAssertNil(studio.videoChoice)
        XCTAssertEqual(requests("POST", "/choose-take").count, 1)
        XCTAssertEqual(studio.takes.first { $0.inUse == true }?.id, "t2")
        XCTAssertEqual(studio.videoNote?.text, "This take is the episode's video now. Its transcript is on the way.")
    }

    func testReplacingAsksFirst() async throws {
        server.transcription = "ready"
        try await open()
        await studio.useAsEpisodeVideo(take: "t2", episode: "e1", title: "First Light")?.value
        let choice = try XCTUnwrap(studio.videoChoice)
        XCTAssertEqual(choice.current, .take("t1"))
        XCTAssertTrue(choice.explanation.contains("will replace it"))
        XCTAssertTrue(choice.explanation.contains("keeps the transcript"))
        XCTAssertTrue(requests("POST", "/choose-take").isEmpty, "nothing changes before a yes")
        await studio.confirm(choice)?.value
        XCTAssertNil(studio.videoChoice)
        XCTAssertEqual(server.inUse, "t2")
    }

    func testAVideoThatArrivedMeanwhileIsAskedAbout() async throws {
        // The list says there's no video; by the time the button is pressed there is one.
        server.inUse = nil
        try await open()
        server.otherVideo = true
        await studio.useAsEpisodeVideo(take: "t2", episode: "e1", title: "First Light")?.value
        let first = try XCTUnwrap(studio.videoChoice)
        XCTAssertEqual(first.current, .other)
        XCTAssertFalse(first.changed)
        // And it changes again before the yes: asked again, not replaced.
        server.inUse = "t1"
        await studio.confirm(first)?.value
        let second = try XCTUnwrap(studio.videoChoice)
        XCTAssertEqual(second.current, .take("t1"))
        XCTAssertTrue(second.changed)
        XCTAssertTrue(requests("POST", "/choose-take").isEmpty)
    }

    func testConflictRefreshesAndExplains() async throws {
        server.inUse = nil
        server.chooseConflict = true
        try await open()
        let before = requests("GET", "/takes").count
        await studio.useAsEpisodeVideo(take: "t2", episode: "e1", title: "First Light")?.value
        XCTAssertEqual(requests("GET", "/takes").count, before + 2, "read before choosing, and again after the refusal")
        XCTAssertTrue(studio.videoNote?.text.contains("nothing was replaced") == true)
        XCTAssertNil(studio.choosingTakeID)
    }

    // MARK: After Send

    func testProgressIsFollowedUntilReady() async throws {
        try await open()
        server.progress = ["transcribing", "transcribing", "ready"]
        let file = try record()
        studio.recordingAppeared(file)
        XCTAssertTrue(requests("GET", "/takes/t9").isEmpty, "nothing to follow before Send")
        studio.send(file)
        try await waitUntil("ready") { studio.sentTakes[file]?.progress == "ready" }
        XCTAssertEqual(studio.sentTakes[file]?.message, "Sent. The transcript is ready.")
        XCTAssertEqual(studio.sentTakes[file]?.listedOnly, false)
        XCTAssertNotNil(PodGlueStudio.link(studio.sentTakes[file]?.appUrl))
        try await waitUntil("stopped") { studio.watchers.isEmpty }
        let asked = requests("GET", "/takes/t9").count
        XCTAssertEqual(asked, 3)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(requests("GET", "/takes/t9").count, asked, "no more asking once it's ready")
    }

    func testFollowingStopsOnFailureOffScreenAndDuringARecording() async throws {
        try await open()
        server.progress = ["failed"]
        let file = try record()
        studio.send(file)
        try await waitUntil("sent") { studio.sentTakes[file] != nil }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(requests("GET", "/takes/t9").isEmpty, "off screen: not asked")
        studio.recordingInProgress = { true }
        studio.recordingAppeared(file)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(requests("GET", "/takes/t9").isEmpty, "recording: not asked")
        studio.recordingInProgress = { false }
        try await waitUntil("failed") { studio.sentTakes[file]?.progress == "failed" && studio.watchers.isEmpty }
        XCTAssertEqual(requests("GET", "/takes/t9").count, 1)

        server.progress = ["transcribing"]
        studio.watch(file)
        try await waitUntil("asked") { requests("GET", "/takes/t9").count > 1 }
        studio.recordingDisappeared(file)
        XCTAssertTrue(studio.watchers.isEmpty)
        try await Task.sleep(nanoseconds: 50_000_000)
        let asked = requests("GET", "/takes/t9").count
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(requests("GET", "/takes/t9").count, asked)
    }

    func testWatchingBacksOff() {
        let delay = PodGlueStudio(config: testConfig, tokenStore: MemoryTokenStore(nil), session: MockHTTP.session).watchDelay
        XCTAssertEqual((1...6).map(delay), [5, 10, 20, 40, 60, 60])
    }

    func testAListedTakeCanBecomeTheVideo() async throws {
        try await open()
        server.attachOutcome = "video_kept"
        server.progress = ["uploaded"]
        let file = try record()
        studio.recordingAppeared(file)
        studio.send(file)
        try await waitUntil("listed") { studio.sentTakes[file]?.progress == "uploaded" && !studio.loadingTakes }
        XCTAssertEqual(studio.sentTakes[file]?.listedOnly, true)
        XCTAssertEqual(studio.sentTakes[file]?.message, PodGlueStudio.listedMessage)
        XCTAssertEqual(studio.takes.first?.id, "t9", "the list has the new take")

        server.progress = ["transcribing"]
        await studio.useAsEpisodeVideo(take: "t9", episode: "e1", title: "First Light")?.value
        await studio.confirm(try XCTUnwrap(studio.videoChoice))?.value
        try await waitUntil("followed again") { studio.sentTakes[file]?.progress == "transcribing" }
        XCTAssertEqual(studio.sentTakes[file]?.listedOnly, false)
    }

    func testNotStartedReasons() {
        XCTAssertTrue(PodGlueStudio.notStarted("not_owner").contains("owner"))
        XCTAssertTrue(PodGlueStudio.notStarted("budget").contains("credit"))
        XCTAssertTrue(PodGlueStudio.notStarted("skipped").contains("skipped"))
        XCTAssertTrue(PodGlueStudio.notStarted(nil).contains("start it in PodGlue"))
    }

    // MARK: Last take: move to Post-Prod

    private func sendRecording() async throws -> PodGlueStudio.SentTake {
        let file = folder.appendingPathComponent("First Light.mov")
        studio.send(file)
        try await waitUntil("sent") { studio.sentTakes[file] != nil }
        return studio.sentTakes[file]!
    }

    func testLastTakeIsOffByDefault() async throws {
        try await open()
        let file = try record()
        XCTAssertFalse(studio.isLastTake(file))
        _ = try await sendRecording()
        XCTAssertTrue(requests("PATCH", "/stage").isEmpty)
    }

    func testLastTakeMovesToPostProd() async throws {
        try await open()
        studio.setLastTake(try record(), true)
        let sent = try await sendRecording()
        XCTAssertEqual(requests("PATCH", "/stage").map { $0.json["stage"] as? String }, ["editing"])
        XCTAssertEqual(sent.stageNote, "Moved to Post-Prod.")
        XCTAssertEqual(studio.episode?.stage, "editing")
    }

    func testTheSettingTicksItAndOneTakeCanSayNo() async throws {
        studio.lastTakeMovesStage = true
        try await open()
        let file = try record()
        XCTAssertTrue(studio.isLastTake(file))
        studio.setLastTake(file, false)
        _ = try await sendRecording()
        XCTAssertTrue(requests("PATCH", "/stage").isEmpty)
    }

    func testAnEpisodeFurtherOnNeverMovesBack() async throws {
        for stage in ["editing", "ready", "published", "something_new"] {
            server = FakeEpisode()
            server.stage = stage
            MockHTTP.reset { [server] in try server!.handle($0) }
            studio = makeStudio(signedIn: true)
            studio.scripts = library
            try await open()
            studio.setLastTake(try record(), true)
            let sent = try await sendRecording()
            XCTAssertTrue(requests("PATCH", "/stage").isEmpty, stage)
            XCTAssertTrue(sent.stageNote?.contains("stayed there") == true, stage)
        }
    }

    func testARefusedMoveStillCountsAsSent() async throws {
        server.stageStatus = 403
        try await open()
        studio.setLastTake(try record(), true)
        let sent = try await sendRecording()
        XCTAssertTrue(sent.stageNote?.contains("couldn't be moved to Post-Prod") == true)
    }
}
