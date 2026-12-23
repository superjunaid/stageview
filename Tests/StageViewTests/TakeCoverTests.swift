import XCTest
@testable import StageView

/// The cover picker's tracking and ranking, on made-up measurements (no footage, no Vision).
final class TakeCoverTests: XCTestCase {
    // MARK: Fixtures

    /// The presenter in the middle of the picture, eyes open, mouth closed, facing the camera.
    private func presenter(quality: Double = 0.6, eyes: Double = 0.3, x: Double = 0.5, width: Double = 0.15,
                           smile: Double = 0, mouth: Double = 0.05, yaw: Double = 0, pitch: Double = 0.05) -> CoverFace {
        CoverFace(box: CGRect(x: x - width / 2, y: 0.5, width: width, height: width * 1.6), quality: quality,
                  leftEye: eyes, rightEye: eyes, smile: smile, mouthOpen: mouth, yaw: yaw, roll: 0, pitch: pitch)
    }

    /// A second person off to the side, bigger than the presenter (nearer the camera).
    private func guest(quality: Double = 0.6, smile: Double = 0, x: Double = 0.18) -> CoverFace {
        CoverFace(box: CGRect(x: x - 0.12, y: 0.35, width: 0.24, height: 0.38), quality: quality,
                  leftEye: 0.3, rightEye: 0.3, smile: smile, mouthOpen: 0.05, yaw: 0, roll: 0, pitch: 0.05)
    }

    /// `count` frames at 10 a second of the presenter alone, with `change` applied to some.
    private func take(_ count: Int = 100, _ change: (Int, inout [CoverFace]) -> Void = { _, _ in }) -> [CoverFrame] {
        (0..<count).map { index in
            var faces = [presenter()]
            change(index, &faces)
            return CoverFrame(time: Double(index) / 10, faces: faces)
        }
    }

    private func pick(_ frames: [CoverFrame], duration: Double? = nil, window: ClosedRange<Double>? = nil) -> CoverRanker.Outcome {
        CoverRanker().pick(CoverTracker().track(frames), duration: duration ?? (frames.last.map { $0.time + 0.1 } ?? 0),
                           window: window)
    }

    private func pickedTime(_ outcome: CoverRanker.Outcome, file: StaticString = #filePath, line: UInt = #line) -> Double? {
        guard case .pick(let pick) = outcome else {
            XCTFail("expected a pick, got \(outcome)", file: file, line: line)
            return nil
        }
        return pick.time
    }

    // MARK: Ranking

    func testPicksTheBestPresenterFrame() {
        let frames = take { index, faces in if index == 42 { faces[0].quality = 0.9 } }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 4.2, accuracy: 0.001)
    }

    func testBlinkIsRejected() {
        let frames = take { index, faces in
            if index == 30 { faces[0] = self.presenter(quality: 0.95, eyes: 0.05) }  // eyes shut, sharpest frame
            if index == 60 { faces[0].quality = 0.8 }
        }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 6.0, accuracy: 0.001)
    }

    func testHalfBlinkIsRejected() {
        let frames = take { index, faces in
            if index == 30 { faces[0] = self.presenter(quality: 0.95, eyes: 0.18) }  // 60% of usual: half shut
            if index == 60 { faces[0].quality = 0.8 }
        }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 6.0, accuracy: 0.001)
    }

    func testOneEyeShutIsRejected() {
        let frames = take { index, faces in
            if index == 30 { faces[0].quality = 0.95; faces[0].rightEye = 0.06 }
            if index == 60 { faces[0].quality = 0.8 }
        }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 6.0, accuracy: 0.001)
    }

    func testLastSecondAndAHalfIsSkipped() {
        // 10 s take; the best frames are in its last 1.5 s.
        let frames = take { index, faces in
            if index >= 86 { faces[0].quality = 0.95 }
            if index == 20 { faces[0].quality = 0.7 }
        }
        XCTAssertEqual(pickedTime(pick(frames, duration: 10)) ?? -1, 2.0, accuracy: 0.001)
    }

    func testTheKeptPartLimitsThePick() {
        // Finishing trims to 1 s ... 7 s: nothing before it, nothing in its last 1.5 s.
        let frames = take { index, faces in
            if index == 5 || index == 65 { faces[0].quality = 0.95 }
            if index == 40 { faces[0].quality = 0.7 }
        }
        XCTAssertEqual(pickedTime(pick(frames, duration: 10, window: 1...7)) ?? -1, 4.0, accuracy: 0.001)
    }

    func testMidWordAndTurnedAwayLose() {
        let frames = take { index, faces in
            if index == 10 { faces[0].quality = 0.95; faces[0].mouthOpen = 0.45 }  // mid-word
            if index == 20 { faces[0].quality = 0.95; faces[0].yaw = 0.8 }        // turned away
            if index == 30 { faces[0].quality = 0.95; faces[0].pitch = 0.4 }      // looking down
            if index == 70 { faces[0].quality = 0.75 }
        }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 7.0, accuracy: 0.001)
    }

    func testSmileWinsATie() {
        let frames = take { index, faces in
            if index == 30 || index == 50 { faces[0].quality = 0.8 }
            if index == 50 { faces[0].smile = 0.06 }
        }
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 5.0, accuracy: 0.001)
    }

    func testFramesWithoutThePresenterAreSkipped() {
        // A cut to a shot with nobody in it, then back.
        let frames = take { index, faces in
            if (40..<60).contains(index) { faces = [] }
            if index == 70 { faces[0].quality = 0.8 }
        }
        let candidates = CoverTracker().track(frames)
        XCTAssertTrue(candidates[40..<60].allSatisfy { $0.presenter == nil })
        XCTAssertEqual(pickedTime(pick(frames)) ?? -1, 7.0, accuracy: 0.001)
    }

    func testNoFaceAtAllIsNoCover() {
        let frames = take { _, faces in faces = [] }
        guard case .none(let reason) = pick(frames) else { return XCTFail("expected no cover") }
        XCTAssertTrue(reason.contains("No face"), reason)
    }

    func testFallsBackToTheBestFrameWithEyesOpen() {
        // Always mid-word and turned a little too far, but the eyes are open in some frames.
        let frames = take { index, faces in
            faces[0].mouthOpen = 0.5
            faces[0].yaw = 0.6
            if index == 25 { faces[0].quality = 0.8 }
            if index == 26 { faces[0].quality = 0.95; faces[0].leftEye = 0.04 }  // a blink still loses
        }
        guard case .pick(let pick) = pick(frames) else { return XCTFail("expected a fallback pick") }
        XCTAssertTrue(pick.relaxed)
        XCTAssertEqual(pick.time, 2.5, accuracy: 0.001)
    }

    func testEyesNeverOpenIsNoCoverWithAReason() {
        let frames = take { _, faces in faces[0].leftEye = 0.05; faces[0].rightEye = 0.05 }
        guard case .none(let reason) = pick(frames) else { return XCTFail("expected no cover") }
        XCTAssertTrue(reason.contains("eyes"), reason)
    }

    // MARK: One person

    func testAnotherPersonsSmileLoses() {
        // The guest beams in one frame (far better than anything the presenter does); the
        // presenter blinks at that moment. The cover must still be the presenter's best frame.
        let frames = take { index, faces in
            faces.append(self.guest())
            if index == 50 {
                faces[0] = self.presenter(quality: 0.4, eyes: 0.05)
                faces[1] = self.guest(quality: 0.99, smile: 0.1)
            }
            if index == 20 { faces[0].quality = 0.7 }
        }
        guard case .pick(let pick) = pick(frames) else { return XCTFail("expected a pick") }
        XCTAssertEqual(pick.time, 2.0, accuracy: 0.001)
        XCTAssertLessThan(pick.score, 0.9)
    }

    func testTrackerStaysOnThePresenterWhenASecondFaceIsLarger() {
        let frames = take { _, faces in faces.append(self.guest()) }
        let candidates = CoverTracker().track(frames)
        XCTAssertTrue(candidates.allSatisfy { ($0.presenter?.box.midX ?? 0) == 0.5 }, "always the middle face")
        XCTAssertTrue(candidates.allSatisfy { $0.otherFaces == 1 })
    }

    func testTrackerFollowsThePresenterMovingAcross() {
        // The presenter drifts from the middle to the right; a guest sits still on the left.
        let frames = take { index, faces in
            faces[0] = self.presenter(x: 0.5 + Double(index) * 0.003)
            faces.insert(self.guest(), at: 0)
        }
        let candidates = CoverTracker().track(frames)
        XCTAssertEqual(Double(candidates.last?.presenter?.box.midX ?? 0), 0.797, accuracy: 0.001)
        XCTAssertTrue(candidates.allSatisfy { ($0.presenter?.box.midX ?? 0) >= 0.5 })
    }

    func testABriefMissIsTolerated() {
        let frames = take { index, faces in if (30..<35).contains(index) { faces = [self.guest()] } }
        let candidates = CoverTracker().track(frames)
        XCTAssertTrue(candidates[30..<35].allSatisfy { $0.presenter == nil }, "the guest is never taken for the presenter")
        XCTAssertNotNil(candidates[35].presenter, "back straight away after a short miss")
    }

    func testReacquiresOnlyNearThePresentersPlace() {
        // The presenter leaves for 3 s; the guest is in the picture the whole time, then the
        // presenter comes back to their spot.
        let frames = take(120) { index, faces in
            faces.append(self.guest())
            if (30..<60).contains(index) { faces.removeFirst() }
        }
        let candidates = CoverTracker().track(frames)
        XCTAssertTrue(candidates[30..<60].allSatisfy { $0.presenter == nil }, "never switches to the guest")
        XCTAssertNil(candidates[60].presenter, "waits to be sure")
        XCTAssertEqual(Double(candidates[70].presenter?.box.midX ?? 0), 0.5, accuracy: 0.001)
    }

    func testLocksOntoTheFaceNearestTheMiddleNotTheBiggest() {
        let frames = (0..<40).map { index in
            CoverFrame(time: Double(index) / 10, faces: [guest(x: 0.8), presenter(x: 0.42), guest(x: 0.15)])
        }
        let lock = CoverTracker().acquire(frames)
        XCTAssertEqual(Double(lock?.midX ?? 0), 0.42, accuracy: 0.001)
    }

    func testAcquiresWhenThePresenterAppearsLate() {
        let frames = take { index, faces in if index < 20 { faces = [] } }
        let candidates = CoverTracker().track(frames)
        XCTAssertNil(candidates[19].presenter)
        XCTAssertNotNil(candidates[20].presenter)
    }

    // MARK: Measurements and files

    func testEyeOpenness() {
        let open = [CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 1.5), CGPoint(x: 10, y: 0), CGPoint(x: 5, y: -1.5)]
        XCTAssertEqual(CoverLandmarks.openness(open) ?? 0, 0.3, accuracy: 0.001)
        let shut = [CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0.2), CGPoint(x: 10, y: 0), CGPoint(x: 5, y: -0.2)]
        XCTAssertEqual(CoverLandmarks.openness(shut) ?? 0, 0.04, accuracy: 0.001)
        XCTAssertNil(CoverLandmarks.openness([CGPoint(x: 1, y: 1)]))
    }

    func testSmileIsCornersAboveTheLips() {
        // y up: corners higher than the middle of the lips is a smile.
        let smile = [CGPoint(x: 0, y: 2), CGPoint(x: 3, y: 0), CGPoint(x: 5, y: -0.5), CGPoint(x: 7, y: 0),
                     CGPoint(x: 10, y: 2), CGPoint(x: 5, y: 0.5)]
        XCTAssertGreaterThan(CoverLandmarks.smile(smile), 0.05)
        let frown = smile.map { CGPoint(x: $0.x, y: -$0.y) }
        XCTAssertLessThan(CoverLandmarks.smile(frown), 0)
    }

    func testSourcePrefersTheISOCamera() {
        let program = URL(fileURLWithPath: "/m/Intro 2026-01-02 at 10.00.00.mov")
        let iso = URL(fileURLWithPath: "/m/Intro 2026-01-02 at 10.00.00 ISO Camera.mov")
        let clean = URL(fileURLWithPath: "/m/Intro 2026-01-02 at 10.00.00 (clean).mov")
        XCTAssertEqual(CoverSource.choose(for: program, exists: { _ in true }).file, iso)
        XCTAssertEqual(CoverSource.choose(for: program, exists: { $0 != iso }).source, .clean)
        XCTAssertEqual(CoverSource.choose(for: program, exists: { $0 != iso && $0 != clean }).file, program)
    }

    func testCoverIsNamedLikeTheVerticalVersion() {
        let finished = URL(fileURLWithPath: "/Movies/StageView/Finished/Lesson 1 - Lighting.mp4")
        XCTAssertEqual(TakeCover.coverURL(forFinished: finished).lastPathComponent, "Lesson 1 - Lighting (Cover).jpg")
    }

    func testTakesWithoutACoverStillLoad() throws {
        let old = #"{"id":"2BC94AE8-5A4E-46BF-A803-342FB3BED8FB","file":"file:///m/a.mov","recorded":"2026-01-01T10:00:00Z","duration":12,"best":true}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let take = try decoder.decode(ScriptLibrary.Take.self, from: Data(old.utf8))
        XCTAssertNil(take.cover)

        var withCover = take
        withCover.cover = ScriptLibrary.Cover(file: URL(fileURLWithPath: "/f/A (Cover).jpg"), time: 3.2, score: 0.8,
                                              source: .program, sourceFile: take.file, note: "From the program recording.")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let again = try decoder.decode(ScriptLibrary.Take.self, from: encoder.encode(withCover))
        XCTAssertEqual(again.cover, withCover.cover)
    }
}
