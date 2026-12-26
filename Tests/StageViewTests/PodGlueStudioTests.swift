import XCTest
@testable import StageView

/// The pieces wired together: a signed-in studio opening an episode, filling the lower third,
/// and remembering which episode a recording belongs to.
@MainActor
final class PodGlueStudioTests: XCTestCase {
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testOpeningAnEpisodeLoadsScriptAndGuestAndTagsTheRecording() async throws {
        MockHTTP.reset { seen in
            switch seen.path.replacingOccurrences(of: apiPrefix, with: "") {
            case "/episodes/e1": .json(["episode": ["id": "e1", "title": "First Light", "stage": "pre_production", "guestId": "g1", "showId": "s1"]])
            case "/episodes/e1/script": .json(["title": "First Light", "source": "blueprint",
                                               "sections": [["title": "Open", "blocks": [["tone": "script", "text": "Hello."]]]]])
            case "/guests/g1": .json(["id": "g1", "name": "Maya Okafor", "headline": "Founder", "bio": NSNull(), "avatarUrl": NSNull()])
            default: .json(["error": ["code": "not_found", "message": "No"]], status: 404)
            }
        }
        let tokens = MemoryTokenStore(PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600), email: "host@example.com"))
        let studio = PodGlueStudio(config: testConfig, tokenStore: tokens, session: MockHTTP.session,
                                   uploadStore: PodGlueUploadStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        XCTAssertEqual(studio.account, .signedIn(email: "host@example.com"))

        let library = ScriptLibrary()
        studio.scripts = library
        var lowerThird = LowerThirdPrefill.Text(title: "", subtitle: "Typed by the host")
        studio.lowerThird = (get: { lowerThird }, set: { lowerThird = $0 })

        studio.open(PodGlueEpisodeSummary(id: "e1", title: "First Light", seasonNumber: nil, episodeNumber: 4,
                                          stage: "pre_production", guestId: "g1"))
        try await waitUntil { studio.guest != nil && !studio.loadingTakes }

        XCTAssertEqual(library.external?.id, "podglue:episode:e1")
        XCTAssertEqual(library.recordingName, "First Light")
        XCTAssertEqual(library.script?.spoken, ["hello"])
        XCTAssertEqual(studio.openEpisodeID, "e1")
        XCTAssertEqual(lowerThird, .init(title: "Maya Okafor", subtitle: "Typed by the host"))

        // Recording: nothing is sent at start (In Studio is set once a take is attached).
        let before = MockHTTP.requests.count
        studio.recordingStarted()
        let file = URL(fileURLWithPath: "/tmp/First Light 2026-11-28.mov")
        studio.recordingFinished(file: file, duration: 61.6)
        XCTAssertEqual(MockHTTP.requests.count, before)
        XCTAssertEqual(studio.recording(for: file), .init(file: file, duration: 61.6, episodeID: "e1", episodeTitle: "First Light"))

        // Signing out forgets it and closes the episode script.
        studio.signOut()
        XCTAssertNil(studio.recording(for: file))
        XCTAssertNil(library.external)
        try await waitUntil { tokens.tokens == nil }
    }

    func testEpisodePickerPagesThroughNewestFirst() async throws {
        MockHTTP.reset { seen in
            let path = seen.path.replacingOccurrences(of: apiPrefix, with: "")
            if path == "/shows" { return .json(["shows": [["id": "s1", "name": "Show", "thumbnailUrl": NSNull()]]]) }
            let offset = URLComponents(url: seen.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "offset" }?.value
            func episode(_ id: String) -> [String: Any] {
                ["id": id, "title": id, "seasonNumber": NSNull(), "episodeNumber": NSNull(), "stage": "idea", "guestId": NSNull()]
            }
            return offset == nil
                ? .json(["episodes": [episode("e3"), episode("e2")], "nextOffset": 2])
                : .json(["episodes": [episode("e1")], "nextOffset": NSNull()])
        }
        let studio = PodGlueStudio(config: testConfig,
                                   tokenStore: MemoryTokenStore(PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture)),
                                   session: MockHTTP.session,
                                   uploadStore: PodGlueUploadStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        studio.showID = nil
        studio.loadShows()
        try await waitUntil { studio.episodes.count == 2 && !studio.loadingList }
        XCTAssertEqual(studio.nextOffset, 2)
        let first = try XCTUnwrap(MockHTTP.requests.last)
        XCTAssertTrue(first.url.query?.contains("limit=50") == true)
        studio.loadMoreEpisodes()
        try await waitUntil { studio.episodes.count == 3 && !studio.loadingList }
        XCTAssertEqual(studio.episodes.map(\.id), ["e3", "e2", "e1"])
        XCTAssertNil(studio.nextOffset)
        XCTAssertTrue(MockHTTP.requests.last?.url.query?.contains("offset=2") == true)
        let count = MockHTTP.requests.count
        studio.loadMoreEpisodes()
        XCTAssertEqual(MockHTTP.requests.count, count, "nothing more after the last page")
        UserDefaults.standard.removeObject(forKey: "podglueShow")
    }

    func testRecordingFromAFolderScriptIsNotOffered() {
        MockHTTP.reset { _ in XCTFail("no request expected"); return .json([:]) }
        let studio = PodGlueStudio(config: testConfig,
                                   tokenStore: MemoryTokenStore(PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture)),
                                   session: MockHTTP.session,
                                   uploadStore: PodGlueUploadStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let scripts = ScriptLibrary()  // kept alive: `studio.scripts` is weak
        studio.scripts = scripts
        studio.recordingStarted()
        let file = URL(fileURLWithPath: "/tmp/x.mov")
        studio.recordingFinished(file: file, duration: 3)
        XCTAssertNil(studio.recording(for: file))
    }
}
