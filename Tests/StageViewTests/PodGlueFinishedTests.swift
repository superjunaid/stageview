import XCTest
@testable import StageView

/// "Send finished to PodGlue": the finished files, marked as finished, with captions.
final class PodGlueFinishedTests: PodGlueEpisodeTestCase {
    private let srt = "1\n00:00:00,000 --> 00:00:01,500\nHello.\n"
    private var script: String { PodGlueStudio.scriptID("e1") }

    private func finishedTake(vertical: Bool = true, captions: String?) throws -> ScriptLibrary.Take {
        var take = ScriptLibrary.Take(file: folder.appendingPathComponent("raw.mov"), recorded: .now, duration: 60)
        let finished = folder.appendingPathComponent("First Light.mp4")
        try Data(repeating: 1, count: 40).write(to: finished)
        take.finished = finished
        if vertical {
            let file = Finishing.verticalFile(for: finished)
            try Data(repeating: 2, count: 30).write(to: file)
            take.finishedVertical = file
        }
        if let captions { try captions.write(to: folder.appendingPathComponent("First Light.srt"), atomically: true, encoding: .utf8) }
        return take
    }

    private func send(_ take: ScriptLibrary.Take) async throws {
        await studio.sendFinished(take, script: script)?.value
        try await waitUntil("sent") {
            if case .sending = studio.finishedSend(take, script: script) { return false }
            return true
        }
    }

    private var attached: [[String: Any]] {
        requests("POST", "/episodes/e1/takes").map(\.json).sorted { ($0["variant"] as? String ?? "") < ($1["variant"] as? String ?? "") }
    }

    func testBothShapesGoAsFinishedCutsWithCaptions() async throws {
        let take = try finishedTake(captions: srt)
        XCTAssertEqual(studio.finishedSend(take, script: script), .ready)
        XCTAssertTrue(MockHTTP.requests.isEmpty, "nothing is sent before the button is pressed")
        try await send(take)
        XCTAssertEqual(attached.map { $0["variant"] as? String }, ["horizontal", "vertical"])
        for body in attached {
            XCTAssertEqual(body["finished"] as? Bool, true)
            XCTAssertEqual(body["captions"] as? String, srt)
            XCTAssertEqual(body["kind"] as? String, "video")
        }
        XCTAssertEqual(studio.finishedSend(take, script: script), .sent("Sent."))
        XCTAssertTrue(studio.sentTakes.isEmpty, "a finished cut isn't followed like a raw take")
        // Pressing again sends nothing more.
        await studio.sendFinished(take, script: script)?.value
        XCTAssertEqual(attached.count, 2)
    }

    func testMissingAndOversizeCaptionsAreLeftOutAndSaid() async throws {
        let take = try finishedTake(vertical: false, captions: nil)
        try await send(take)
        XCTAssertEqual(attached.count, 1)
        XCTAssertNil(attached[0]["captions"])
        XCTAssertEqual(attached[0]["finished"] as? Bool, true)
        guard case .sent(let message) = studio.finishedSend(take, script: script) else { return XCTFail("not sent") }
        XCTAssertTrue(message.contains("without captions"))

        let file = folder.appendingPathComponent("big.srt")
        try (srt + String(repeating: "a", count: FinishedCaptions.maxBytes)).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(FinishedCaptions.read(file).text)
        XCTAssertTrue(FinishedCaptions.read(file).note?.contains("512 KB") == true)
        // Exactly at the limit is fine; text that isn't captions isn't.
        try (srt + String(repeating: "a", count: FinishedCaptions.maxBytes - srt.utf8.count)).write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNotNil(FinishedCaptions.read(file).text)
        try "Just words.".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(FinishedCaptions.read(file).text)
        XCTAssertNil(FinishedCaptions.read(nil).text)
    }

    func testFinishingAgainOffersTheNewVersion() async throws {
        let take = try finishedTake(vertical: false, captions: srt)
        try await send(take)
        try Data(repeating: 3, count: 60).write(to: take.finished!)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: take.finished!.path)
        XCTAssertEqual(studio.finishedSend(take, script: script), .ready)
    }

    func testAnInterruptedSendOfAnOlderVersionStartsOver() throws {
        let take = try finishedTake(vertical: false, captions: srt)
        var job = PodGlueUploadJob(file: take.finished!, episodeID: "e1", episodeTitle: "First Light", size: 40, durationSeconds: 1)
        job.finished = true
        job.fileModified = PodGlueStudio.modified(take.finished!)
        job.uploadID = "u1"
        job.etags = [1: "x"]
        let kept = try JSONDecoder().decode(PodGlueUploadJob.self, from: JSONEncoder().encode(job))
        XCTAssertEqual(PodGlueStudio.current(kept), kept, "the same file carries on")
        try Data(repeating: 3, count: 60).write(to: take.finished!)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: take.finished!.path)
        let fresh = PodGlueStudio.current(kept)
        XCTAssertNil(fresh.uploadID)
        XCTAssertEqual(fresh.etags, [:])
        XCTAssertEqual(fresh.size, 60)
        XCTAssertEqual(fresh.id, kept.id)
    }

    func testARawTakeIsNotMarkedFinished() async throws {
        try await open()
        let file = try record()
        studio.send(file)
        try await waitUntil("sent") { studio.sentTakes[file] != nil }
        let body = try XCTUnwrap(attached.first)
        XCTAssertNil(body["finished"])
        XCTAssertNil(body["variant"])
        XCTAssertNil(body["captions"])
    }

    func testOnlyForPodGlueEpisodesWhileSignedIn() throws {
        let take = try finishedTake(captions: srt)
        XCTAssertEqual(studio.finishedSend(take, script: "/scripts/one.md"), .unavailable)
        XCTAssertNil(studio.sendFinished(take, script: "/scripts/one.md"))
        let signedOut = makeStudio(signedIn: false)
        signedOut.scripts = library
        XCTAssertEqual(signedOut.finishedSend(take, script: script), .unavailable)
        XCTAssertNil(signedOut.sendFinished(take, script: script))
        XCTAssertNil(PodGlueStudio.episodeID(fromScript: "podglue:episode:"))
        XCTAssertTrue(MockHTTP.requests.isEmpty)
    }

    func testOldTakesStillLoad() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = """
        {"podglue:episode:e1":[{"id":"\(UUID().uuidString)","file":"file:///tmp/a.mov","recorded":"2026-06-01T10:00:00Z","duration":12,"best":true}]}
        """
        let takes = try decoder.decode([String: [ScriptLibrary.Take]].self, from: Data(old.utf8))
        let take = try XCTUnwrap(takes["podglue:episode:e1"]?.first)
        XCTAssertTrue(PodGlueStudio.finishedFiles(take).isEmpty)
    }
}
