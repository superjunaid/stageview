import XCTest
@testable import StageView

final class PodGlueAPITests: XCTestCase {
    private var tokens: FixedTokens!
    private var api: PodGlueAPI!

    override func setUp() {
        tokens = FixedTokens()
        api = PodGlueAPI(config: testConfig, session: MockHTTP.session, tokens: tokens)
    }

    private func only() throws -> MockHTTP.Seen {
        XCTAssertEqual(MockHTTP.requests.count, 1)
        let request = try XCTUnwrap(MockHTTP.requests.first)
        XCTAssertEqual(request.headers["Authorization"], "Bearer access-1")
        XCTAssertEqual(request.url.host, "api.example.test")
        return request
    }

    func testShows() async throws {
        MockHTTP.reset { _ in .json(["shows": [["id": "s1", "name": "The Show", "thumbnailUrl": "https://x/t.png"],
                                               ["id": "s2", "name": "Other", "thumbnailUrl": NSNull()]]]) }
        let shows = try await api.shows()
        let request = try only()
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "\(apiPrefix)/shows")
        XCTAssertEqual(shows, [PodGlueShow(id: "s1", name: "The Show", thumbnailUrl: "https://x/t.png"),
                               PodGlueShow(id: "s2", name: "Other", thumbnailUrl: nil)])
    }

    func testEpisodesWithFilters() async throws {
        MockHTTP.reset { _ in .json(["episodes": [["id": "e1", "title": "Pilot", "seasonNumber": 1, "episodeNumber": 3,
                                                   "stage": "pre_production", "guestId": "g1"],
                                                  ["id": "e2", "title": "Solo", "seasonNumber": NSNull(), "episodeNumber": NSNull(),
                                                   "stage": "idea", "guestId": NSNull()]], "nextOffset": 70]) }
        let page = try await api.episodes(show: "s 1", stage: "idea", query: "pilot & more", limit: 20, offset: 50)
        let episodes = page.episodes
        XCTAssertEqual(page.nextOffset, 70)
        let request = try only()
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "\(apiPrefix)/shows/s 1/episodes")
        XCTAssertTrue(request.url.absoluteString.contains("/shows/s%201/episodes"))
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query, [URLQueryItem(name: "stage", value: "idea"), URLQueryItem(name: "q", value: "pilot & more"),
                               URLQueryItem(name: "limit", value: "20"), URLQueryItem(name: "offset", value: "50")])
        XCTAssertEqual(episodes.count, 2)
        XCTAssertEqual(episodes[0].number, "S1 E3")
        XCTAssertEqual(episodes[0].guestId, "g1")
        XCTAssertNil(episodes[1].number)
        XCTAssertNil(episodes[1].guestId)
    }

    func testEpisodesWithoutFiltersHasNoQuery() async throws {
        MockHTTP.reset { _ in .json(["episodes": [], "nextOffset": NSNull()]) }
        let page = try await api.episodes(show: "s1")
        XCTAssertNil(try only().url.query)
        XCTAssertNil(page.nextOffset, "null on the last page")
    }

    func testEpisodeLimitIsClamped() async throws {
        MockHTTP.reset { _ in .json(["episodes": [], "nextOffset": NSNull()]) }
        _ = try await api.episodes(show: "s1", limit: 500)
        XCTAssertEqual(URLComponents(url: try only().url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "limit", value: "100")])
    }

    func testEpisode() async throws {
        MockHTTP.reset { _ in .json(["episode": ["id": "e1", "title": "Pilot", "stage": "recorded", "guestId": "g1", "showId": "s1"]]) }
        let episode = try await api.episode("e1")
        XCTAssertEqual(try only().path, "\(apiPrefix)/episodes/e1")
        XCTAssertEqual(episode, PodGlueEpisode(id: "e1", title: "Pilot", stage: "recorded", guestId: "g1", showId: "s1"))
    }

    func testScript() async throws {
        MockHTTP.reset { _ in .json(["title": "Pilot", "source": "recording_script", "sections": [
            ["title": "Intro", "blocks": [["tone": "script", "text": "Hello there."],
                                          ["tone": "reference", "cue": "B-roll", "text": "Show the logo"]]],
        ]]) }
        let script = try await api.script(episode: "e1")
        XCTAssertEqual(try only().path, "\(apiPrefix)/episodes/e1/script")
        XCTAssertEqual(script?.source, "recording_script")
        XCTAssertEqual(script?.sections.first?.blocks, [
            .init(tone: .script, text: "Hello there."),
            .init(tone: .reference, cue: "B-roll", text: "Show the logo"),
        ])
    }

    func testMissingScriptIsNil() async throws {
        MockHTTP.reset { _ in .json(["error": ["code": "script_not_found", "message": "No script"]], status: 404) }
        let script = try await api.script(episode: "e1")
        XCTAssertNil(script)
    }

    func testGuest() async throws {
        MockHTTP.reset { _ in .json(["id": "g1", "name": "Maya Okafor", "headline": "Founder, Northwind Labs",
                                     "bio": NSNull(), "avatarUrl": NSNull()]) }
        let guest = try await api.guest("g1")
        XCTAssertEqual(try only().path, "\(apiPrefix)/guests/g1")
        XCTAssertEqual(guest, PodGlueGuestCard(id: "g1", name: "Maya Okafor", headline: "Founder, Northwind Labs", bio: nil, avatarUrl: nil))
    }

    func testSetStage() async throws {
        MockHTTP.reset { _ in .json(["stage": "recorded"]) }
        let stage = try await api.setStage(episode: "e1", to: .recorded)
        let request = try only()
        XCTAssertEqual(request.method, "PATCH")
        XCTAssertEqual(request.path, "\(apiPrefix)/episodes/e1/stage")
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        XCTAssertEqual(request.json["stage"] as? String, "recorded")
        XCTAssertEqual(stage, "recorded")
    }

    func testCreateUpload() async throws {
        MockHTTP.reset { _ in .json(["uploadId": "u1", "partSize": 8_388_608]) }
        let created = try await api.createUpload(episode: "e1", filename: "Pilot.mov", size: 123_456_789, kind: "video")
        let request = try only()
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "\(apiPrefix)/uploads")
        XCTAssertEqual(request.json["episodeId"] as? String, "e1")
        XCTAssertEqual(request.json["filename"] as? String, "Pilot.mov")
        XCTAssertEqual((request.json["size"] as? NSNumber)?.int64Value, 123_456_789)
        XCTAssertEqual(request.json["kind"] as? String, "video")
        XCTAssertEqual(created, PodGlueUploadCreated(uploadId: "u1", partSize: 8_388_608))
    }

    func testSignParts() async throws {
        MockHTTP.reset { _ in .json(["parts": [["number": 2, "url": "https://storage.test/p2?sig=1"]]]) }
        let parts = try await api.signParts(upload: "u1", numbers: [2])
        let request = try only()
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "\(apiPrefix)/uploads/u1/parts")
        XCTAssertEqual(request.json["numbers"] as? [Int], [2])
        XCTAssertEqual(parts, [PodGlueSignedPart(number: 2, url: URL(string: "https://storage.test/p2?sig=1")!)])
    }

    func testListParts() async throws {
        MockHTTP.reset { _ in .json(["parts": [["number": 1, "etag": "\"abc\""]]]) }
        let parts = try await api.listParts(upload: "u1")
        let request = try only()
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "\(apiPrefix)/uploads/u1/parts")
        XCTAssertEqual(parts, [PodGlueUploadedPart(number: 1, etag: "\"abc\"")])
    }

    func testCompleteUpload() async throws {
        MockHTTP.reset { _ in .json(["mediaUrl": "https://media.test/e1.mov"]) }
        let url = try await api.completeUpload("u1", parts: [.init(number: 1, etag: "a"), .init(number: 2, etag: "b")])
        let request = try only()
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "\(apiPrefix)/uploads/u1/complete")
        let parts = try XCTUnwrap(request.json["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["number"] as? Int }, [1, 2])
        XCTAssertEqual(parts.map { $0["etag"] as? String }, ["a", "b"])
        XCTAssertEqual(url, "https://media.test/e1.mov")
    }

    func testAttachTake() async throws {
        MockHTTP.reset { _ in .json(["take": ["id": "t1", "episodeId": "e1"], "stage": "recorded",
                                     "transcription": "not_queued", "transcriptionReason": "budget"]) }
        let attached = try await api.attachTake(episode: "e1", upload: "u1", kind: "video", durationSeconds: 754)
        let request = try only()
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "\(apiPrefix)/episodes/e1/takes")
        XCTAssertEqual(request.json["uploadId"] as? String, "u1")
        XCTAssertEqual(request.json["kind"] as? String, "video")
        XCTAssertEqual(request.json["durationSeconds"] as? Int, 754)
        XCTAssertEqual(request.json["source"] as? String, "stageview")
        XCTAssertEqual(attached.take?.id, "t1")
        XCTAssertEqual(attached.stage, "recorded")
        XCTAssertEqual(attached.transcription, "not_queued")
        XCTAssertEqual(attached.transcriptionReason, "budget")
    }

    func testUnauthorizedRefreshesOnceAndRetries() async throws {
        MockHTTP.reset { seen in
            seen.headers["Authorization"] == "Bearer access-1"
                ? .json(["error": ["code": "invalid_token", "message": "Expired"]], status: 401)
                : .json(["shows": []])
        }
        let shows = try await api.shows()
        XCTAssertEqual(shows, [])
        XCTAssertEqual(tokens.refreshes, 1)
        XCTAssertEqual(MockHTTP.requests.map { $0.headers["Authorization"] }, ["Bearer access-1", "Bearer access-2"])
    }

    func testErrorEnvelopeBecomesReadableError() async {
        MockHTTP.reset { _ in
            var reply = MockHTTP.Reply.json(["error": ["code": "missing_scope", "message": "StageView can't change stages."]], status: 403)
            reply.headers["x-request-id"] = "req-123"
            return reply
        }
        do {
            _ = try await api.setStage(episode: "e1", to: .editing)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? PodGlueError, .api(status: 403, code: "missing_scope", message: "StageView can't change stages.", requestID: "req-123"))
            XCTAssertEqual((error as? PodGlueError)?.requestID, "req-123")
            XCTAssertEqual(error.localizedDescription, "StageView can't change stages.")
        }
        XCTAssertFalse(tokens.ended, "a missing scope doesn't sign out")
    }

    func testOtherUnauthorizedIsNotRetried() async {
        MockHTTP.reset { _ in .json(["error": ["code": "app_token_required", "message": "Use an app token."]], status: 401) }
        do {
            _ = try await api.shows()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? PodGlueError)?.code, "app_token_required")
        }
        XCTAssertEqual(tokens.refreshes, 0)
        XCTAssertEqual(MockHTTP.requests.count, 1)
    }

    func testRevokedGrantSignsOut() async {
        for code in ["grant_revoked", "no_grant"] {
            tokens.ended = false
            MockHTTP.reset { _ in .json(["error": ["code": code, "message": "Access was removed."]], status: 403) }
            do {
                _ = try await api.shows()
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? PodGlueError, .signedOut)
            }
            XCTAssertTrue(tokens.ended, code)
            XCTAssertEqual(MockHTTP.requests.count, 1)
        }
    }

    func testPlainMessagesForRefusalsAHostCanActOn() {
        for (code, status) in [("too_large", 413), ("unsupported_type", 422), ("workspace_type_not_supported", 409)] {
            let data = try! JSONSerialization.data(withJSONObject: ["error": ["code": code, "message": "server words"]])
            let error = PodGlueAPI.error(status: status, data: data)
            XCTAssertEqual(error.code, code)
            XCTAssertEqual(error.localizedDescription, PodGlueAPI.plainMessages[code])
            XCTAssertNotEqual(error.localizedDescription, "server words")
        }
        let other = PodGlueAPI.error(status: 400, data: Data(#"{"error":{"code":"invalid_stage","message":"Unknown stage."}}"#.utf8))
        XCTAssertEqual(other.localizedDescription, "Unknown stage.")
    }

    func testStorageAndAPIOutagesAreRetryable() {
        XCTAssertTrue(PodGlueUploader.isRetryable(.api(status: 502, code: "storage_unavailable", message: "")))
        XCTAssertTrue(PodGlueUploader.isRetryable(.api(status: 503, code: "api_unavailable", message: "")))
        XCTAssertFalse(PodGlueUploader.isRetryable(.api(status: 422, code: "size_mismatch", message: "")))
    }

    func testErrorWithoutEnvelope() {
        XCTAssertEqual(PodGlueAPI.error(status: 502, data: Data("Bad gateway".utf8)).code, "http_502")
    }

    func testStageOrderAndLabels() {
        XCTAssertEqual(PodGlueStage.allCases.map(\.rawValue), ["idea", "pre_production", "recorded", "editing", "ready", "published"])
        XCTAssertEqual(PodGlueStage.recorded.label, "In Studio")
        XCTAssertEqual(PodGlueStage.editing.label, "Post-Prod")
        XCTAssertLessThan(PodGlueStage.pre_production.order, PodGlueStage.recorded.order)
    }
}
