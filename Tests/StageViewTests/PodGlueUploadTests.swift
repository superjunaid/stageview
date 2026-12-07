import XCTest
@testable import StageView

/// A fake PodGlue + storage: 10-byte parts, ETags "etag-<n>", and switches to make things fail.
private final class FakeServer {
    let lock = NSLock()
    var uploadID = "u1"
    var partSize = 10
    var serverParts: [Int: String] = [:]
    var listStatus = 200
    var failPartOnce: Set<Int> = []
    var failPartAlways: Set<Int> = []
    var attachStage = "recorded"
    var transcription: [String: Any] = ["transcription": "queued"]
    /// Parts storage "lost": complete answers upload_incomplete until they're sent again.
    var lostParts: Set<Int> = []
    var created = 0
    var putBodies: [Int: Data] = [:]

    func handle(_ seen: MockHTTP.Seen) throws -> MockHTTP.Reply {
        lock.lock(); defer { lock.unlock() }
        let path = seen.path.replacingOccurrences(of: apiPrefix, with: "")
        switch (seen.method, path) {
        case ("POST", "/uploads"):
            created += 1
            uploadID = "u\(created + 1)"
            return .json(["uploadId": uploadID, "partSize": partSize])
        case ("GET", _) where path.hasSuffix("/parts"):
            guard listStatus == 200 else { return .json(["error": ["code": "upload_not_found", "message": "Gone"]], status: listStatus) }
            return .json(["parts": serverParts.sorted { $0.key < $1.key }.map { ["number": $0.key, "etag": $0.value] }])
        case ("POST", _) where path.hasSuffix("/parts"):
            let numbers = seen.json["numbers"] as? [Int] ?? []
            return .json(["parts": numbers.map { ["number": $0, "url": "https://storage.test/\(uploadID)/\($0)"] }])
        case ("PUT", _):
            let number = Int(seen.url.lastPathComponent)!
            if failPartAlways.contains(number) { return MockHTTP.Reply(status: 500) }
            if failPartOnce.remove(number) != nil { return MockHTTP.Reply(status: 503) }
            putBodies[number] = seen.body
            serverParts[number] = "etag-\(number)"
            return MockHTTP.Reply(status: 200, headers: ["ETag": "etag-\(number)"])
        case ("POST", _) where path.hasSuffix("/complete"):
            if !lostParts.isEmpty {
                lostParts.forEach { serverParts[$0] = nil }
                lostParts = []
                return .json(["error": ["code": "upload_incomplete", "message": "Missing parts"]], status: 400)
            }
            return .json(["mediaUrl": "https://media.test/\(uploadID).mov"])
        case ("POST", _) where path.hasSuffix("/takes"):
            return .json(["take": ["id": "t1"], "stage": attachStage].merging(transcription) { $1 })
        case ("PATCH", _) where path.hasSuffix("/stage"):
            return .json(["stage": seen.json["stage"] as? String ?? ""])
        default:
            return .json(["error": ["code": "not_found", "message": "No route \(seen.method) \(path)"]], status: 404)
        }
    }
}

final class PodGlueUploadTests: XCTestCase {
    private var server: FakeServer!
    private var uploader: PodGlueUploader!
    private var file: URL!
    private var store: PodGlueUploadStore!
    private let contents = Data((0..<25).map { UInt8($0) })  // 3 parts: 10, 10, 5

    override func setUpWithError() throws {
        server = FakeServer()
        MockHTTP.reset { [server] in try server!.handle($0) }
        let api = PodGlueAPI(config: testConfig, session: MockHTTP.session, tokens: FixedTokens())
        uploader = PodGlueUploader(api: api, storage: MockHTTP.session)
        uploader.backoff = { _ in 0 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("podglue-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("Pilot 2026-11-28 at 10.00.00.mov")
        try contents.write(to: file)
        store = PodGlueUploadStore(url: folder.appendingPathComponent("uploads.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private func newJob() -> PodGlueUploadJob {
        PodGlueUploadJob(file: file, episodeID: "e1", episodeTitle: "Pilot", size: Int64(contents.count), durationSeconds: 75)
    }

    private func send(_ job: PodGlueUploadJob, progress: ((Double) -> Void)? = nil) async throws -> PodGlueUploadJob {
        try await uploader.send(job, save: { [store] in store!.save($0) }, progress: { progress?($0) })
    }

    private func requests(_ method: String, suffix: String = "") -> [MockHTTP.Seen] {
        MockHTTP.requests.filter { $0.method == method && $0.path.hasSuffix(suffix) }
    }

    func testPartMath() {
        var job = newJob()
        job.partSize = 10
        XCTAssertEqual(job.partCount, 3)
        XCTAssertEqual(job.missingParts, [1, 2, 3])
        XCTAssertEqual(job.range(ofPart: 3).offset, 20)
        XCTAssertEqual(job.range(ofPart: 3).length, 5)
        job.etags = [1: "a", 3: "c"]
        XCTAssertEqual(job.missingParts, [2])
        XCTAssertEqual(job.uploadedBytes, 15)
        XCTAssertEqual(job.fraction, 0.6, accuracy: 0.001)
    }

    func testFullSendUploadsEveryPartCompletesAndAttaches() async throws {
        var reported: [Double] = []
        let done = try await send(newJob()) { reported.append($0) }

        XCTAssertEqual(server.created, 1)
        XCTAssertEqual(requests("PUT").count, 3)
        XCTAssertEqual(server.putBodies[1], contents[0..<10])
        XCTAssertEqual(server.putBodies[3], contents[20..<25])
        XCTAssertNil(requests("PUT").first?.headers["Authorization"], "signed storage links don't get the PodGlue token")

        let complete = try XCTUnwrap(requests("POST", suffix: "/complete").first)
        let parts = try XCTUnwrap(complete.json["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["number"] as? Int }, [1, 2, 3])
        XCTAssertEqual(parts.map { $0["etag"] as? String }, ["etag-1", "etag-2", "etag-3"])

        let attach = try XCTUnwrap(requests("POST", suffix: "/episodes/e1/takes").first)
        XCTAssertEqual(attach.json["uploadId"] as? String, "u2")
        XCTAssertEqual(attach.json["durationSeconds"] as? Int, 75)
        XCTAssertEqual(attach.json["source"] as? String, "stageview")
        XCTAssertTrue(requests("PATCH").isEmpty, "attach already moved it to In Studio")

        XCTAssertTrue(done.attached)
        XCTAssertEqual(done.stage, "recorded")
        XCTAssertEqual(done.mediaURL, "https://media.test/u2.mov")
        XCTAssertEqual(reported.last, 1)
        XCTAssertEqual(reported, reported.sorted(), "progress only goes up")
    }

    func testPartsGoThreeAtATime() async throws {
        let big = Data(repeating: 7, count: 95)  // 10 parts
        try big.write(to: file)
        MockHTTP.delay = 0.05
        let job = PodGlueUploadJob(file: file, episodeID: "e1", episodeTitle: "Pilot", size: Int64(big.count), durationSeconds: 1)
        _ = try await send(job)
        XCTAssertEqual(requests("PUT").count, 10)
        XCTAssertLessThanOrEqual(MockHTTP.maxInFlight, 3, "at most three parts at once")
        XCTAssertGreaterThan(MockHTTP.maxInFlight, 1, "parts do overlap")
    }

    func testFailedPartIsRetried() async throws {
        server.failPartOnce = [2]
        let done = try await send(newJob())
        XCTAssertTrue(done.attached)
        XCTAssertEqual(requests("PUT").filter { $0.url.lastPathComponent == "2" }.count, 2)
        XCTAssertEqual(requests("POST", suffix: "/parts").count, 4, "the refused link is signed again")
    }

    func testInterruptedSendIsSavedAndResumesFromServerParts() async throws {
        server.failPartAlways = [3]
        do {
            _ = try await send(newJob())
            XCTFail("expected the send to stop")
        } catch {}
        XCTAssertEqual(requests("PUT").filter { $0.url.lastPathComponent == "3" }.count, uploader.attempts)

        // What a relaunch finds on disk.
        let saved = try XCTUnwrap(store.load().first)
        XCTAssertEqual(saved.uploadID, "u2")
        XCTAssertEqual(saved.partSize, 10)
        XCTAssertEqual(saved.etags, [1: "etag-1", 2: "etag-2"])
        XCTAssertFalse(saved.attached)

        // The network is back; StageView carries on from what PodGlue says it has.
        server.failPartAlways = []
        MockHTTP.reset { [server] in try server!.handle($0) }
        let done = try await send(saved)

        XCTAssertEqual(server.created, 1, "no new upload")
        XCTAssertEqual(requests("GET", suffix: "/uploads/u2/parts").count, 1)
        XCTAssertEqual(requests("PUT").map { $0.url.lastPathComponent }, ["3"], "only the missing part")
        XCTAssertTrue(done.attached)
    }

    func testResumeTrustsServerOverLocalRecord() async throws {
        var job = newJob()
        job.uploadID = "u2"
        job.partSize = 10
        job.etags = [1: "etag-1", 2: "etag-2", 3: "stale"]  // the server never got part 3
        server.uploadID = "u2"
        server.serverParts = [1: "etag-1", 2: "etag-2"]
        _ = try await send(job)
        XCTAssertEqual(requests("PUT").map { $0.url.lastPathComponent }, ["3"])
    }

    func testExpiredUploadStartsOver() async throws {
        var job = newJob()
        job.uploadID = "old"
        job.partSize = 10
        job.etags = [1: "x"]
        server.listStatus = 404
        let done = try await send(job)
        XCTAssertEqual(server.created, 1)
        XCTAssertEqual(requests("PUT").count, 3)
        XCTAssertTrue(done.attached)
    }

    func testCompletedButNotAttachedOnlyAttaches() async throws {
        var job = newJob()
        job.uploadID = "u9"
        job.partSize = 10
        job.etags = [1: "a", 2: "b", 3: "c"]
        job.mediaURL = "https://media.test/u9.mov"
        _ = try await send(job)
        XCTAssertEqual(MockHTTP.requests.map { "\($0.method) \($0.path.replacingOccurrences(of: apiPrefix, with: ""))" },
                       ["POST /episodes/e1/takes"])
    }

    func testUploadIncompleteRefillsMissingPartsOnce() async throws {
        server.lostParts = [2]
        let done = try await send(newJob())
        XCTAssertEqual(requests("POST", suffix: "/complete").count, 2)
        XCTAssertEqual(requests("GET", suffix: "/parts").count, 1, "asks storage what it has")
        XCTAssertEqual(requests("PUT").map { $0.url.lastPathComponent }.filter { $0 == "2" }.count, 2)
        XCTAssertTrue(done.attached)
    }

    func testTranscriptionOutcomeIsKeptAndWorded() async throws {
        let done = try await send(newJob())
        XCTAssertEqual(done.transcription, "queued")
        XCTAssertEqual(done.sentMessage, "Sent.")

        server.transcription = ["transcription": "not_queued", "transcriptionReason": "not_owner"]
        var job = try await send(newJob())
        XCTAssertEqual(job.transcriptionReason, "not_owner")
        XCTAssertEqual(job.sentMessage, "Sent. The show owner can start the transcript in PodGlue.")

        server.transcription = ["transcription": "not_queued", "transcriptionReason": "budget"]
        job = try await send(newJob())
        XCTAssertEqual(job.sentMessage, "Sent. Transcript not started: out of transcription credit.")

        server.transcription = ["transcription": "not_needed"]
        job = try await send(newJob())
        XCTAssertEqual(job.sentMessage, "Sent.")
    }

    func testEarlyStageIsMovedToInStudioAfterAttach() async throws {
        server.attachStage = "pre_production"
        let done = try await send(newJob())
        let patch = try XCTUnwrap(requests("PATCH").first)
        XCTAssertEqual(patch.path, "\(apiPrefix)/episodes/e1/stage")
        XCTAssertEqual(patch.json["stage"] as? String, "recorded")
        XCTAssertEqual(done.stage, "recorded")
    }

    func testLaterStageIsNeverMovedBack() async throws {
        server.attachStage = "editing"
        let done = try await send(newJob())
        XCTAssertTrue(requests("PATCH").isEmpty)
        XCTAssertEqual(done.stage, "editing")
    }

    func testMissingFileFailsWithoutCalls() async {
        try? FileManager.default.removeItem(at: file)
        do {
            _ = try await send(newJob())
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? PodGlueUploader.Failure, .fileMissing)
        }
        XCTAssertTrue(MockHTTP.requests.isEmpty)
    }

    func testRefusalIsNotRetried() async {
        MockHTTP.reset { _ in .json(["error": ["code": "plan_limit", "message": "Uploads need a paid plan."]], status: 403) }
        do {
            _ = try await send(newJob())
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Uploads need a paid plan.")
        }
        XCTAssertEqual(MockHTTP.requests.count, 1)
    }

    func testStoreKeepsJobsAcrossInstances() {
        var job = newJob()
        store.save(job)
        job.etags = [1: "a"]
        store.save(job)
        let reopened = PodGlueUploadStore(url: store.url)
        XCTAssertEqual(reopened.load(), [job])
        reopened.remove(job.id)
        XCTAssertEqual(store.load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    }
}
