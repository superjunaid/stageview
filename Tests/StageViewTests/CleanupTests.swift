import AVFoundation
import XCTest
@testable import StageView

/// Clean Up's planner and its cutting, on made-up transcripts and a generated movie (no footage).
final class CleanupTests: XCTestCase {
    static let script = PrompterScript(markdown: """
        # Lighting basics
        > Smile here, then start.
        Light comes from the window on your left side. Put the key light high and a little to the side.
        Then add a soft fill on the other side of your face.
        """, fallbackTitle: "Lighting")

    /// Timed words: 0.3 s each, 0.1 s apart. "|2.5|" makes the gap before the next word 2.5 s.
    static func words(_ text: String, from start: Double = 0.5) -> [Cleanup.Word] {
        var words: [Cleanup.Word] = []
        var time = start
        for token in text.split(separator: " ") {
            if token.hasPrefix("|"), let gap = Double(token.trimmingCharacters(in: CharacterSet(charactersIn: "|"))) {
                time += gap - 0.1
                continue
            }
            words.append(Cleanup.Word(start: time, end: time + 0.3, text: String(token)))
            time += 0.4
        }
        return words
    }

    static func plan(_ text: String, script: PrompterScript = script) -> (plan: Cleanup.Plan, words: [Cleanup.Word]) {
        let words = words(text)
        let plan = Cleanup.plan(script: script, words: words, duration: (words.last?.end ?? 0) + 1)
        return (plan, words)
    }

    /// The words left after the plan's ticked cuts, folded for comparing.
    static func kept(_ plan: Cleanup.Plan, _ words: [Cleanup.Word]) -> [String] {
        let kept = plan.kept
        return words.filter { word in kept.contains { $0.contains((word.start + word.end) / 2) } }
            .map { Cleanup.canonical($0.text) }
    }

    static let fullRead = "Light comes from the window on your left side. Put the key light high and a little to the side. "
        + "Then add a soft fill on the other side of your face."

    private func assertNoSplitWords(_ plan: Cleanup.Plan, _ words: [Cleanup.Word], file: StaticString = #filePath, line: UInt = #line) {
        for cut in plan.cuts {
            for word in words {
                let inside = word.start >= cut.start && word.end <= cut.end
                let outside = word.end <= cut.start || word.start >= cut.end
                XCTAssertTrue(inside || outside, "\(cut.kind) \(cut.start)-\(cut.end) splits \"\(word.text)\" \(word.start)-\(word.end)",
                              file: file, line: line)
            }
        }
    }

    // MARK: Mistakes

    func testCleanReadHasNoMistakes() {
        let (plan, words) = Self.plan(Self.fullRead)
        XCTAssertTrue(plan.cuts.isEmpty, "\(plan.cuts)")
        XCTAssertEqual(Self.kept(plan, words), Self.script.spoken)
        XCTAssertEqual(plan.summary, "No mistakes found")
    }

    func testRepeatedSentenceKeepsTheLastRead() {
        let (plan, words) = Self.plan("Light comes from the window on your left side. |0.8| " + Self.fullRead)
        let mistakes = plan.cuts.filter { $0.kind != .pause }
        XCTAssertEqual(mistakes.count, 1, "\(plan.cuts)")
        XCTAssertEqual(mistakes.first?.kind, .retake)
        XCTAssertEqual(mistakes.first?.removed, "Light comes from the window on your left side.")
        XCTAssertEqual(mistakes.first?.reason, "Repeated line: kept your second read")
        XCTAssertEqual(mistakes.first?.apply, true)
        // The first read goes: what's left starts with the second read's first word.
        XCTAssertLessThan(mistakes[0].end, words[9].start)
        XCTAssertGreaterThan(mistakes[0].end, words[8].end)
        XCTAssertEqual(Self.kept(plan, words), Self.script.spoken)
        assertNoSplitWords(plan, words)
    }

    func testFalseStartIsCut() {
        let (plan, words) = Self.plan("Light comes from the window on your left side. Put the key |0.6| Put the key light high "
            + "and a little to the side. Then add a soft fill on the other side of your face.")
        let mistakes = plan.cuts.filter { $0.kind != .pause }
        XCTAssertEqual(mistakes.count, 1, "\(plan.cuts)")
        XCTAssertEqual(mistakes.first?.kind, .falseStart)
        XCTAssertEqual(mistakes.first?.removed, "Put the key")
        XCTAssertEqual(Self.kept(plan, words), Self.script.spoken)
        assertNoSplitWords(plan, words)
    }

    func testThreeAttemptsKeepTheThird() {
        let (plan, words) = Self.plan("Light comes from the |0.5| Light comes from the window on |0.5| " + Self.fullRead)
        let mistakes = plan.cuts.filter { $0.kind != .pause }
        XCTAssertEqual(mistakes.count, 1, "\(plan.cuts)")
        XCTAssertEqual(mistakes.first?.removed, "Light comes from the Light comes from the window on")
        XCTAssertEqual(Self.kept(plan, words), Self.script.spoken)
        // The third read is whole: the cut ends before its first word.
        XCTAssertLessThanOrEqual(mistakes[0].end, words[10].start)
        assertNoSplitWords(plan, words)

        let full = Self.plan("Light comes from the window on your left side. |0.5| Light comes from the window on your left side. |0.5| "
            + Self.fullRead)
        let retakes = full.plan.cuts.filter { $0.kind != .pause }
        XCTAssertEqual(retakes.count, 1, "\(full.plan.cuts)")
        XCTAssertEqual(retakes.first?.reason, "Repeated line: kept your third read")
        XCTAssertEqual(Self.kept(full.plan, full.words), Self.script.spoken)
    }

    func testAsideBetweenLinesIsCut() {
        let (plan, words) = Self.plan("Light comes from the window on your left side. |0.8| hold on let me redo that |0.8| "
            + "Put the key light high and a little to the side. Then add a soft fill on the other side of your face.")
        let asides = plan.cuts.filter { $0.kind == .offScript }
        XCTAssertEqual(asides.count, 1, "\(plan.cuts)")
        XCTAssertEqual(asides.first?.removed, "hold on let me redo that")
        XCTAssertEqual(asides.first?.apply, true)
        XCTAssertEqual(Self.kept(plan, words), Self.script.spoken)
        assertNoSplitWords(plan, words)
    }

    func testAdLibWithoutCuesIsProposedButKept() {
        let (plan, words) = Self.plan("Light comes from the window on your left side. Honestly this is my favourite trick ever. "
            + "Put the key light high and a little to the side. Then add a soft fill on the other side of your face.")
        let asides = plan.cuts.filter { $0.kind == .offScript }
        XCTAssertEqual(asides.count, 1, "\(plan.cuts)")
        XCTAssertEqual(asides.first?.apply, false, "an ad-lib without cue words stays unless ticked")
        XCTAssertTrue(Self.kept(plan, words).contains("favourite"))
        XCTAssertEqual(plan.summary, "No cuts chosen")
    }

    func testMostlyOffScriptTakeProposesNothing() {
        let (plan, _) = Self.plan("So today I just want to talk freely about my week and what happened at the studio "
            + "with the new camera and the lights we bought, it was a lot of fun honestly. Light comes from the window.")
        XCTAssertTrue(plan.cuts.isEmpty, "\(plan.cuts)")
        XCTAssertTrue(plan.note?.contains("isn't the script") ?? false, plan.note ?? "")
    }

    func testLongPauseIsTightenedAndShortPauseKept() {
        let (plan, words) = Self.plan("Light comes from the window on your left side. |2.5| Put the key light high and a little to "
            + "the side. |0.8| Then add a soft fill on the other side of your face.")
        XCTAssertEqual(plan.cuts.count, 1, "\(plan.cuts)")
        let pause = plan.cuts[0]
        XCTAssertEqual(pause.kind, .pause)
        XCTAssertEqual(pause.duration, 2.0, accuracy: 0.001, "2.5 s becomes 0.5 s")
        XCTAssertEqual(pause.start, words[8].end + 0.25, accuracy: 0.001)
        XCTAssertEqual(plan.removedSeconds, 2.0, accuracy: 0.001)
        XCTAssertEqual(plan.summary, "Found 1 long pause, 2.0 s shorter")
        assertNoSplitWords(plan, words)

        var settings = Cleanup.Settings()
        settings.pauseLimit = 3
        XCTAssertTrue(Cleanup.plan(script: Self.script, words: words, duration: words.last!.end + 1, settings: settings).cuts.isEmpty)
    }

    /// Loud (60 dB) where there are words and in `extra`, quiet (0 dB) elsewhere, every 10 ms.
    static func levels(_ words: [Cleanup.Word], extra: [ClosedRange<Double>] = [], duration: Double) -> Cleanup.Levels {
        Cleanup.Levels(db: (0..<Int(duration * 100)).map { index in
            let time = Double(index) / 100
            let loud = words.contains { time >= $0.start && time < $0.end } || extra.contains { $0.contains(time) }
            return loud ? 60 : 0
        })
    }

    func testCutsStayInTheQuiet() {
        let text = "Light comes from the window on your left side. |2.5| Put the key light high and a little to "
            + "the side. Then add a soft fill on the other side of your face."
        let words = Self.words(text)
        let duration = words.last!.end + 1
        // The last word before the pause runs on 0.4 s past where the transcript ends it.
        let tail = words[8].end...(words[8].end + 0.4)
        let plan = Cleanup.plan(script: Self.script, words: words, duration: duration,
                                levels: Self.levels(words, extra: [tail], duration: duration))
        XCTAssertEqual(plan.cuts.count, 1, "\(plan.cuts)")
        XCTAssertGreaterThanOrEqual(plan.cuts[0].start, tail.upperBound, "the cut starts after the sound ends")
        XCTAssertLessThanOrEqual(plan.cuts[0].end, words[9].start)

        // Sound in the middle of the gap (a word the transcript missed): the pause isn't cut.
        let missed = (words[8].end + 1)...(words[8].end + 1.5)
        let kept = Cleanup.plan(script: Self.script, words: words, duration: duration,
                                levels: Self.levels(words, extra: [missed], duration: duration))
        XCTAssertTrue(kept.cuts.isEmpty, "\(kept.cuts)")
    }

    func testJoinAfterARetakeLeavesAboutOnePause() {
        // A long silence around the try that goes: the join is left with half a pause each side.
        let (plan, words) = Self.plan("Light comes from the window on your left side. |3| Put the key |3| Put the key light high "
            + "and a little to the side. Then add a soft fill on the other side of your face.")
        let mistake = try? XCTUnwrap(plan.cuts.first { $0.kind != .pause })
        XCTAssertEqual(mistake?.start ?? 0, words[8].end + 0.25, accuracy: 0.001)
        XCTAssertEqual(mistake?.end ?? 0, words[12].start - 0.25, accuracy: 0.001)
        XCTAssertEqual(plan.cuts.filter { $0.kind == .pause }.count, 0, "\(plan.cuts)")
    }

    func testCutsMergeWhenAdjacent() {
        func cut(_ start: Double, _ end: Double, _ kind: Cleanup.Kind = .retake) -> Cleanup.Cut {
            Cleanup.Cut(id: 0, start: start, end: end, kind: kind, reason: kind.title, confidence: 0.9, removed: "x",
                        before: "", after: "", apply: true)
        }
        let merged = Cleanup.merge([cut(2.03, 3, .pause), cut(1, 2), cut(5, 6)])
        XCTAssertEqual(merged.map(\.start), [1, 5])
        XCTAssertEqual(merged.map(\.end), [3, 6])
        XCTAssertEqual(merged.first?.kind, .retake, "the longer cut names it")
        // With a word between them they stay apart; with none, they join.
        let word = [Cleanup.Word(start: 3.5, end: 3.8, text: "light")]
        XCTAssertEqual(Cleanup.merge([cut(1, 3), cut(4, 5)], words: word).count, 2)
        XCTAssertEqual(Cleanup.merge([cut(1, 3), cut(4, 5)], words: [Cleanup.Word(start: 6, end: 6.3, text: "x")]).count, 1)
        // A ticked cut never swallows an unticked one.
        var off = cut(3, 4)
        off.apply = false
        XCTAssertEqual(Cleanup.merge([cut(1, 3), off]).count, 2)
    }

    func testArabicScriptAlignsWithFolding() {
        let script = PrompterScript(markdown: """
            # عنوان الحلقة
            أنا أحب القراءة كثيرا في المساء. الكتاب صديق جيد للإنسان في كل وقت.
            """, fallbackTitle: "عربي")
        XCTAssertEqual(script.languageCode, "ar")
        // Speech recognition writes hamza seats and tā' marbūṭa its own way.
        let (plan, words) = Self.plan("انا احب القراءه كثيرا في المساء. |0.8| انا احب القراءه كثيرا في المساء. الكتاب صديق جيد للانسان في كل وقت.",
                                      script: script)
        let mistakes = plan.cuts.filter { $0.kind != .pause }
        XCTAssertEqual(mistakes.count, 1, "\(plan.cuts)")
        XCTAssertEqual(mistakes.first?.kind, .retake)
        XCTAssertEqual(Self.kept(plan, words), script.spoken)
    }

    func testHeadingsAndNotesAreNotExpected() {
        XCTAssertFalse(Self.script.spoken.contains("basics"), "headings aren't read")
        XCTAssertFalse(Self.script.spoken.contains("smile"), "notes aren't read")
        // Reading the script without them is a clean read, and saying the note isn't a mistake
        // the planner can place.
        let (plan, _) = Self.plan(Self.fullRead)
        XCTAssertTrue(plan.cuts.isEmpty)
        XCTAssertEqual(Cleanup.sentenceRanges(Self.script), [0...8, 9...19, 20...31])
    }

    func testNumbersMatchTheirWords() {
        XCTAssertEqual(Cleanup.canonical("6"), "six")
        XCTAssertEqual(Cleanup.canonical("1st"), "first")
        XCTAssertEqual(Cleanup.canonical("Twenty,"), "twenty")
        XCTAssertEqual(Cleanup.canonical("700"), "700")
    }

    // MARK: Plans in takes.json

    func testPlanRoundTripsAndOldFilesLoad() throws {
        var (plan, _) = Self.plan("Light comes from the window on your left side. |0.8| " + Self.fullRead)
        plan.reviewed = true
        plan.finishedCuts = 1
        let data = try JSONEncoder().encode(plan)
        XCTAssertEqual(try JSONDecoder().decode(Cleanup.Plan.self, from: data), plan)

        // A plan written before the optional fields.
        let old = #"{"duration": 12.5, "cuts": [{"id": 1, "start": 1, "end": 2, "kind": "pause", "reason": "Pause", "confidence": 0.9, "removed": "", "before": "a", "after": "b", "apply": true}]}"#
        let loaded = try JSONDecoder().decode(Cleanup.Plan.self, from: Data(old.utf8))
        XCTAssertFalse(loaded.reviewed)
        XCTAssertFalse(loaded.automatic)
        XCTAssertNil(loaded.finishedCuts)
        XCTAssertEqual(loaded.kept, [0...1, 2...12.5])

        // A take from before Clean Up has no plan; one with a plan keeps it.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let take = #"{"id": "6F1E3C1A-1C2B-4E7A-9B1D-1A2B3C4D5E6F", "file": "file:///tmp/Take.mov", "recorded": "2026-01-01T10:00:00Z", "duration": 12.5, "best": true}"#
        XCTAssertNil(try decoder.decode(ScriptLibrary.Take.self, from: Data(take.utf8)).cleanup)
        var withPlan = try decoder.decode(ScriptLibrary.Take.self, from: Data(take.utf8))
        withPlan.cleanup = plan
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let again = try decoder.decode(ScriptLibrary.Take.self, from: encoder.encode(withPlan))
        XCTAssertEqual(again.cleanup, plan)
    }

    // MARK: Segment math

    func testKeptSegments() {
        let kept = Cleanup.keptSegments(cutting: [4...5, 1...2, 1.5...3, 9.98...10], duration: 10)
        XCTAssertEqual(kept, [0...1, 3...4, 5...9.98])
        XCTAssertEqual(Cleanup.length(of: kept), 6.98, accuracy: 1e-9)
        // A sliver between two cuts goes too.
        XCTAssertEqual(Cleanup.keptSegments(cutting: [1...2, 2.02...3], duration: 4), [0...1, 3...4])
        XCTAssertEqual(Cleanup.keptSegments(cutting: [], duration: 4), [0...4])

        XCTAssertEqual(Cleanup.takeTime(0.5, kept: kept), 0.5, accuracy: 1e-9)
        XCTAssertEqual(Cleanup.takeTime(1.5, kept: kept), 3.5, accuracy: 1e-9)
        XCTAssertEqual(Cleanup.takeTime(2.5, kept: kept), 5.5, accuracy: 1e-9)
        XCTAssertEqual(Cleanup.cleanedTime(5.5, kept: kept) ?? -1, 2.5, accuracy: 1e-9)
        XCTAssertNil(Cleanup.cleanedTime(1.5, kept: kept))

        let pieces = Cleanup.pieces(of: 0.5...2.5, kept: kept)
        XCTAssertEqual(pieces.map(\.source), [0.5...1, 3...4, 5...5.5])
        XCTAssertEqual(pieces.map(\.at), [0, 0.5, 1.5])
        XCTAssertEqual(pieces.reduce(0) { $0 + $1.source.upperBound - $1.source.lowerBound }, 2, accuracy: 1e-9)
    }

    func testSpliceKeepsLengthAndCrossfades() {
        let rate = 1000.0
        // 1 s of 1.0, then 1 s of -1.0.
        let samples = [Float](repeating: 1, count: 1000) + [Float](repeating: -1, count: 1000)
        let kept: [ClosedRange<Double>] = [0...0.5, 1.5...2]
        let out = Cleanup.splice(samples, kept: kept, sampleRate: rate, crossfade: 0.04)
        XCTAssertEqual(out.count, 1000, "exactly the kept length, so the sound stays with the picture")
        XCTAssertEqual(out[0], 1)
        XCTAssertEqual(out[999], -1)
        // Across the join it ramps from one side to the other, never jumping.
        let jumps = zip(out, out.dropFirst()).map { abs($0 - $1) }
        XCTAssertLessThan(jumps.max() ?? 0, 0.1)
        XCTAssertEqual(out[480], 1)
        XCTAssertEqual(out[520], -1)
        XCTAssertEqual(Cleanup.splice(samples, kept: [0...2], sampleRate: rate), samples)
    }

    // MARK: Cutting a movie

    /// A 4 s movie, 30 fps, with a white flash and a tone together at 0.5, 1.5, 2.5 and 3.5 s.
    /// After cutting, each flash and its tone must still land together.
    func testCleanedMovieMatchesThePlanAndStaysInSync() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CleanupTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let flashes = [0.5, 1.5, 2.5, 3.5]
        let take = try await Self.makeMovie(in: folder, flashes: flashes)

        let kept: [ClosedRange<Double>] = [0...1.0, 1.4...2.2, 3.3...4.0]
        let expected = [0.5, 1.1, 2.0]  // where the kept flashes land
        let length = Cleanup.length(of: kept)

        // The preview composition: picture and sound, hard cuts.
        let preview = try await CleanupRender.composition(of: take, kept: kept)
        let previewLength = try await preview.load(.duration).seconds
        XCTAssertEqual(previewLength, length, accuracy: 1.0 / 30)
        let previewFlashes = try await Self.flashes(in: preview)
        let previewTones = try await Self.tones(in: Finishing.readMono(preview))
        XCTAssertEqual(previewFlashes.count, 3, "\(previewFlashes)")
        XCTAssertEqual(previewTones.count, 3, "\(previewTones)")
        for (flash, tone) in zip(previewFlashes, previewTones) { XCTAssertEqual(flash, tone, accuracy: 1.0 / 30) }

        // Finishing's path: the sound spliced with crossfades, the picture put together from
        // the same parts.
        let original = try await Finishing.readMono(take)
        let spliced = Cleanup.splice(original, kept: kept, sampleRate: Finishing.sampleRate)
        XCTAssertEqual(Double(spliced.count) / Finishing.sampleRate, length, accuracy: 1.0 / Finishing.sampleRate)
        let audioURL = folder.appendingPathComponent("spliced.caf")
        try Finishing.writePCM(spliced, to: audioURL)
        let range = CMTimeRange(start: .zero, end: CMTime(seconds: length, preferredTimescale: 48_000))
        let finished = try await Finishing.compose(video: take, range: range, audio: audioURL, kept: kept)
        let finishedLength = try await finished.load(.duration).seconds
        XCTAssertEqual(finishedLength, length, accuracy: 1.0 / 30)
        let videoFlashes = try await Self.flashes(in: finished)
        let tones = Self.tones(in: spliced)
        XCTAssertEqual(videoFlashes.count, 3, "\(videoFlashes)")
        XCTAssertEqual(tones.count, 3, "\(tones)")
        for index in 0..<3 {
            XCTAssertEqual(videoFlashes[index], expected[index], accuracy: 1.0 / 30)
            XCTAssertEqual(tones[index], expected[index], accuracy: 0.01)
            XCTAssertEqual(videoFlashes[index], tones[index], accuracy: 1.0 / 30, "picture and sound together")
        }
    }

    /// Picture (H.264) and sound (PCM) written separately, put together as one asset.
    static func makeMovie(in folder: URL, flashes: [Double]) async throws -> AVAsset {
        let videoURL = folder.appendingPathComponent("picture.mov")
        let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160,
            kCVPixelBufferHeightKey as String: 96,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<120 {
            let time = Double(frame) / 30
            let bright = flashes.contains { time >= $0 - 0.001 && time < $0 + 0.1 - 0.001 }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 96, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw XCTSkip("Couldn't make a frame.") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), bright ? 255 : 0, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")

        let rate = 48_000.0
        var tone = [Float](repeating: 0, count: Int(4 * rate))
        for flash in flashes {
            for i in Int(flash * rate)..<Int((flash + 0.1) * rate) { tone[i] = 0.5 * Float(sin(2 * .pi * 1000 * Double(i) / rate)) }
        }
        let audioURL = folder.appendingPathComponent("sound.caf")
        try Finishing.writePCM(tone, to: audioURL)

        let take = AVMutableComposition()
        let picture = AVURLAsset(url: videoURL), sound = AVURLAsset(url: audioURL)
        let length = CMTime(value: 4 * 48_000, timescale: 48_000)
        let range = CMTimeRange(start: .zero, duration: length)
        guard let pictureTrack = try await picture.loadTracks(withMediaType: .video).first,
              let soundTrack = try await sound.loadTracks(withMediaType: .audio).first,
              let video = take.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = take.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw XCTSkip("Couldn't read the generated movie.") }
        try video.insertTimeRange(range, of: pictureTrack, at: .zero)
        try audio.insertTimeRange(range, of: soundTrack, at: .zero)
        return take
    }

    /// When each white flash starts, from the decoded frames.
    static func flashes(in asset: AVAsset) async throws -> [Double] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        reader.startReading()
        var onsets: [Double] = []
        var wasBright = false
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let pixels = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let middle = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer) / 2 + CVPixelBufferGetWidth(buffer) * 2
            let bright = pixels[middle] > 128
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            if bright && !wasBright { onsets.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
            wasBright = bright
        }
        return onsets
    }

    /// When each burst of tone starts, in 48 kHz samples.
    static func tones(in samples: [Float]) -> [Double] {
        var onsets: [Double] = []
        var quietSince = 0
        for (index, sample) in samples.enumerated() {
            if abs(sample) > 0.05 {
                if index - quietSince > 2400 { onsets.append(Double(index) / Finishing.sampleRate) }
                quietSince = index
            }
        }
        return onsets
    }
}
