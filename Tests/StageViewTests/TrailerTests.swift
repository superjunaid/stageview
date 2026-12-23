import AVFoundation
import XCTest
@testable import StageView

/// Trailers on made-up transcripts and a generated movie (no footage): candidates, scoring, the
/// planner's rules, swapping, captions, titles and the render's timing.
final class TrailerTests: XCTestCase {
    /// Timed words for sentences said one after another: 0.3 s a word, 0.1 s between words and
    /// `pause` between sentences.
    static func words(_ sentences: [String], from start: Double = 1, pause: Double = 0.6) -> [Cleanup.Word] {
        var words: [Cleanup.Word] = []
        var time = start
        for sentence in sentences {
            for token in sentence.split(separator: " ") {
                words.append(Cleanup.Word(start: time, end: time + 0.3, text: String(token)))
                time += 0.4
            }
            time += pause - 0.1
        }
        return words
    }

    static let neutral: (String) -> Double = { _ in 0 }

    /// A made-up talk: about 3 minutes of sentences, a few of them strong.
    static let talk: [String] = {
        var sentences: [String] = []
        for round in 0..<6 {
            // Plain sentences, each different (a sentence said again would count as a retake).
            func letter(_ number: Int) -> String { String(UnicodeScalar(UInt8(97 + number))) }
            sentences += (0..<5).map { index in
                "Our week \((0..<11).map { "r\(letter(round))s\(letter(index))w\(letter($0))" }.joined(separator: " "))."
            }
            if round == 1 { sentences.append("Why do most people quit right before it starts to work for them?") }
            if round == 2 { sentences.append("We had 15,000 people on the waiting list by the end of March in Ohio.") }
            if round == 3 { sentences.append("Nobody tells you that the first version will embarrass you completely.") }
            if round == 4 { sentences.append("That's why the real asset is the habit of finishing what you start.") }
        }
        return sentences
    }()

    static func talkPlan(length: Trailer.Length = .short) -> (plan: Trailer.Plan, input: Trailer.Candidates, duration: Double) {
        let words = words(talk)
        let duration = (words.last?.end ?? 0) + 1
        let input = Trailer.candidates(words: words, kept: [0...duration], duration: duration, sentiment: neutral)
        guard case .plan(let plan) = Trailer.plan(input, kept: [0...duration], duration: duration, length: length,
                                                  frames: nil, title: "Talk") else {
            XCTFail("expected a plan")
            return (Trailer.Plan(length: length, bites: [], title: ""), input, duration)
        }
        return (plan, input, duration)
    }

    // MARK: Words

    func testNumbersMergeLikePodGlue() {
        let words = [
            Cleanup.Word(start: 0, end: 0.3, text: "We"), Cleanup.Word(start: 0.4, end: 0.6, text: "had"),
            Cleanup.Word(start: 0.7, end: 0.9, text: "15"), Cleanup.Word(start: 0.95, end: 1.2, text: ",000"),
            Cleanup.Word(start: 1.3, end: 1.5, text: "fans,"), Cleanup.Word(start: 1.6, end: 1.8, text: "40"),
            Cleanup.Word(start: 1.85, end: 1.9, text: "%"), Cleanup.Word(start: 2.0, end: 2.3, text: "in"),
            Cleanup.Word(start: 2.4, end: 2.6, text: "2019,"), Cleanup.Word(start: 2.7, end: 2.9, text: "300"),
            Cleanup.Word(start: 3.0, end: 3.2, text: "1"), Cleanup.Word(start: 3.8, end: 3.9, text: ".5"),
        ]
        let merged = Trailer.mergeNumbers(words).map(\.text)
        XCTAssertEqual(merged, ["We", "had", "15,000", "fans,", "40%", "in", "2019,", "300", "1", ".5"],
                       "a year and a count stay apart, and pieces said far apart aren't joined")
        XCTAssertEqual(Trailer.numberJoin("15,", "000"), "15,000")
        XCTAssertEqual(Trailer.numberJoin("1", ".5"), "1.5")
        XCTAssertNil(Trailer.numberJoin("fifteen", ",000"))
        let joined = Trailer.mergeNumbers(words)[2]
        XCTAssertEqual(joined.start, 0.7)
        XCTAssertEqual(joined.end, 1.2)
    }

    // MARK: Candidates

    func testCandidatesAreWholeSentencesInsideKeptParts() {
        let sentences = [
            "You should never wait for permission to start your work.",
            "I read this line twice because I tripped over it badly.",
            "The best ideas come from the problems you live with every day.",
            "Every single week we shipped something small and learned from it.",
        ]
        let words = Self.words(sentences)
        let duration = words.last!.end + 1
        // Clean Up cut the middle of the second sentence.
        let second = words.firstIndex { $0.text == "I" }!
        let cut = (words[second + 3].start - 0.05)...(words[second + 6].end + 0.05)
        let kept = Cleanup.keptSegments(cutting: [cut], duration: duration)
        let input = Trailer.candidates(words: words, kept: kept, duration: duration, sentiment: Self.neutral)
        XCTAssertEqual(input.sentences.count, 3, "the sentence with a cut in it is left out")
        XCTAssertFalse(input.candidates.contains { $0.text.contains("tripped") })
        let starts = Set(input.sentences.map(\.first))
        for candidate in input.candidates {
            XCTAssertTrue(starts.contains(candidate.first), "starts at a sentence: \(candidate.text)")
            XCTAssertTrue(Trailer.endsSentence(input.words[candidate.last].text), "ends a sentence: \(candidate.text)")
            XCTAssertTrue(kept.contains { $0.lowerBound <= candidate.start && candidate.end <= $0.upperBound }, "inside one kept part")
            XCTAssertFalse(candidate.start < cut.upperBound && cut.lowerBound < candidate.end, "never across the cut")
            XCTAssertGreaterThanOrEqual(candidate.duration, Trailer.minimumBite)
            XCTAssertLessThanOrEqual(candidate.duration, Trailer.maximumBite)
        }
        // Words that never finish a sentence aren't a candidate.
        let unfinished = Self.words(["This sentence just trails off without"])
        XCTAssertTrue(Trailer.candidates(words: unfinished, kept: [0...10], duration: 10, sentiment: Self.neutral).sentences.isEmpty)
    }

    func testASentenceSaidAgainKeepsTheLaterRead() {
        let words = Self.words([
            "The best ideas come from problems you live with.",
            "The best ideas come from the problems you live with.",
            "Every week we shipped something small.",
        ])
        let sentences = Trailer.sentences(words: words, kept: [0...30])
        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0].text, "The best ideas come from the problems you live with.")
    }

    func testScoringPrefersStandaloneHooks() {
        let words = Self.words([
            "And that's why you should never wait for anyone at all.",
            "You should never wait for permission to start your work.",
            "It was the worst mistake I made that year by far.",
        ])
        let input = Trailer.candidates(words: words, kept: [0...30], duration: 30, sentiment: Self.neutral)
        let leaning = input.candidates.first { $0.text.hasPrefix("And that's why") && !$0.text.contains("permission") }!
        let standalone = input.candidates.first { $0.text.hasPrefix("You should") && !$0.text.contains("worst") }!
        let referring = input.candidates.first { $0.text.hasPrefix("It was") }!
        XCTAssertFalse(leaning.standalone)
        XCTAssertFalse(referring.standalone)
        XCTAssertTrue(standalone.standalone)
        XCTAssertGreaterThan(standalone.scores[.hook]!, leaning.scores[.hook]!)
        XCTAssertGreaterThan(standalone.scores[.hook]!, referring.scores[.hook]!)
        // A question to the viewer makes a hook; a payoff phrase late in the talk makes a payoff.
        let question = Trailer.score(Trailer.Candidate(first: 0, last: 0, start: 0, end: 5, text: "Why do you quit right before it works?",
                                                      position: 0.2, standalone: true, scores: [:]), sentenceCount: 1, sentiment: 0)
        let statement = Trailer.score(Trailer.Candidate(first: 0, last: 0, start: 0, end: 5, text: "We quit right before it worked out.",
                                                       position: 0.2, standalone: true, scores: [:]), sentenceCount: 1, sentiment: 0)
        XCTAssertGreaterThan(question.scores[.hook]!, statement.scores[.hook]!)
        let early = Trailer.score(Trailer.Candidate(first: 0, last: 0, start: 0, end: 5, text: "That's why the habit matters most.",
                                                   position: 0.1, standalone: true, scores: [:]), sentenceCount: 1, sentiment: 0)
        var late = early
        late.position = 0.9
        late = Trailer.score(late, sentenceCount: 1, sentiment: 0)
        XCTAssertGreaterThan(late.scores[.payoff]!, early.scores[.payoff]!)
        // Signing off is never trailer material.
        let signOff = Trailer.score(Trailer.Candidate(first: 0, last: 0, start: 0, end: 5, text: "Thanks for watching and subscribe for more.",
                                                     position: 0.95, standalone: true, scores: [:]), sentenceCount: 1, sentiment: 0)
        XCTAssertLessThan(signOff.scores[.point]!, statement.scores[.point]!)
    }

    // MARK: Planning

    func testPlannerFollowsTheSoloRules() {
        let (plan, _, _) = Self.talkPlan()
        XCTAssertEqual(plan.bites.first?.role, .hook)
        XCTAssertTrue(Trailer.rolesInOrder(plan.bites), "\(plan.bites.map(\.role))")
        let points = plan.bites.filter { $0.role == .point }.count
        XCTAssertTrue((1...3).contains(points), "\(points) points")
        XCTAssertLessThanOrEqual(plan.bites.filter { $0.role == .payoff }.count, 1)
        for bite in plan.bites {
            XCTAssertGreaterThanOrEqual(bite.duration, Trailer.minimumBite - 0.2, bite.text)
            XCTAssertLessThanOrEqual(bite.duration, Trailer.maximumBite, bite.text)
            XCTAssertLessThanOrEqual(bite.start, bite.speechStart)
            XCTAssertGreaterThanOrEqual(bite.end, bite.speechEnd)
        }
        XCTAssertLessThanOrEqual(plan.total, Trailer.Length.short.upper)
        XCTAssertGreaterThanOrEqual(plan.total, Trailer.Length.short.lower)
        XCTAssertTrue(plan.warnings.isEmpty, "\(plan.warnings)")
        for (a, b) in zip(plan.bites, plan.bites.dropFirst()) { XCTAssertFalse(a.overlaps(b)) }
        // The strong lines are what's picked: the question as the hook, the "that's why" line as the payoff.
        XCTAssertTrue(plan.bites[0].text.contains("Why do most people quit"), plan.bites[0].text)
        XCTAssertTrue(plan.bites.contains { $0.role == .payoff && $0.text.contains("real asset") }, "\(plan.bites.map(\.text))")
        // The same take always gives the same trailer.
        XCTAssertEqual(Self.talkPlan().plan, plan)

        let long = Self.talkPlan(length: .long).plan
        XCTAssertGreaterThan(long.total, plan.total)
        XCTAssertLessThanOrEqual(long.total, Trailer.Length.long.upper)
        XCTAssertTrue(Trailer.rolesInOrder(long.bites))
    }

    func testOptionalBitesAreDroppedToFitAndNothingIsPadded() {
        // Every sentence runs about 12 s: a hook, a payoff and a point would be 36 s and more.
        let long = (0..<12).map { index in
            (0..<30).map { "w\(index)x\($0)" }.joined(separator: " ") + "."
        }
        let words = Self.words(long, pause: 1.5)
        let duration = words.last!.end + 1
        let input = Trailer.candidates(words: words, kept: [0...duration], duration: duration, sentiment: Self.neutral)
        XCTAssertFalse(input.candidates.isEmpty)
        guard case .plan(let plan) = Trailer.plan(input, kept: [0...duration], duration: duration, length: .short,
                                                  frames: nil, title: "T") else { return XCTFail("expected a plan") }
        XCTAssertLessThanOrEqual(plan.total, Trailer.Length.short.upper)
        XCTAssertEqual(plan.bites.filter { $0.role == .hook }.count, 1)
        XCTAssertEqual(plan.bites.filter { $0.role == .point }.count, 1, "the hook and one point stay")
        XCTAssertFalse(plan.bites.contains { $0.role == .payoff }, "the payoff went to fit")
        XCTAssertFalse(plan.warnings.isEmpty, "short of the target, it says so rather than padding")
        for bite in plan.bites { XCTAssertLessThanOrEqual(bite.duration, Trailer.maximumBite) }
    }

    func testTooShortTakesAreRefused() {
        let words = Self.words(["This is a short take.", "It has a few lines in it.", "Then it ends right here."])
        let input = Trailer.candidates(words: words, kept: [0...20], duration: 20, sentiment: Self.neutral)
        XCTAssertTrue(input.tooShort)
        guard case .tooShort = Trailer.plan(input, kept: [0...20], duration: 20, length: .short, frames: nil, title: "T") else {
            return XCTFail("a take under 25 s of sentences has no trailer")
        }
    }

    func testAlternativesSwapWithoutOverlapAndCycle() {
        var (plan, _, _) = Self.talkPlan()
        guard let index = plan.bites.indices.first(where: { plan.nextAlternative($0) != nil }) else {
            return XCTFail("some bite has another moment")
        }
        let original = plan.bites[index]
        XCTAssertLessThanOrEqual(original.alternatives.count, Trailer.maximumAlternatives)
        plan.swap(index)
        let swapped = plan.bites[index]
        XCTAssertNotEqual(swapped.text, original.text)
        XCTAssertEqual(swapped.role, original.role)
        for (other, bite) in plan.bites.enumerated() where other != index { XCTAssertFalse(bite.overlaps(swapped)) }
        XCTAssertTrue(swapped.alternatives.contains { $0.text == original.text }, "the one swapped out can come back")
        for _ in 0..<(original.alternatives.count) { plan.swap(index) }
        XCTAssertEqual(plan.bites[index].text, original.text, "swapping cycles through the moments")
    }

    func testEditingKeepsRolesInOrderAndRequiredBites() {
        var (plan, _, _) = Self.talkPlan()
        XCTAssertFalse(plan.canMove(0, by: 1) && plan.bites[1].role != .hook, "the hook can't move below a point")
        XCTAssertFalse(plan.canRemove(0), "the hook stays")
        let points = plan.bites.indices.filter { plan.bites[$0].role == .point }
        if points.count >= 2 {
            XCTAssertTrue(plan.canMove(points[0], by: 1))
            let first = plan.bites[points[0]].text
            plan.move(points[0], by: 1)
            XCTAssertEqual(plan.bites[points[1]].text, first)
        }
        while plan.bites.filter({ $0.role == .point }).count > 1 {
            plan.remove(plan.bites.firstIndex { $0.role == .point }!)
        }
        XCTAssertFalse(plan.canRemove(plan.bites.firstIndex { $0.role == .point }!), "the last point stays")
        XCTAssertTrue(Trailer.rolesInOrder(plan.bites))
    }

    // MARK: Cutting

    func testCutsSitInMeasuredSilenceOrFadeAtTheBoundary() {
        // 20 ms frames: quiet until 1.0 s, speech 1.0 to 3.0 s, quiet to 3.5 s, speech again.
        let db = (0..<250).map { frame -> Double in
            let time = Double(frame) * Trailer.Frames.hop
            return (time >= 1.0 && time < 3.0) || time >= 3.5 ? -20 : -70
        }
        let frames = Trailer.Frames(db: db)
        let first = Cleanup.Word(start: 1.0, end: 1.3, text: "Hello")
        let last = Cleanup.Word(start: 2.6, end: 3.0, text: "there.")
        let next = Cleanup.Word(start: 3.5, end: 3.8, text: "Next")
        let threshold = Trailer.Frames.threshold(frames.frames(from: 0, to: 5))
        let snapIn = Trailer.snapIn(frames, first: first, previous: nil, floor: 0, threshold: threshold)
        XCTAssertEqual(snapIn.at, 0.9, accuracy: 0.021, "100 ms before the speech, in the quiet")
        XCTAssertEqual(snapIn.fade, 0)
        let snapOut = Trailer.snapOut(frames, last: last, next: next, ceiling: 10, threshold: threshold)
        XCTAssertEqual(snapOut.at, 3.15, accuracy: 0.021, "150 ms after the last word")
        XCTAssertEqual(snapOut.fade, 0)
        // Words that run together: the boundary, with a 12 ms fade, and never out of the kept part.
        let loud = Trailer.Frames(db: [Double](repeating: -20, count: 250))
        let previous = Cleanup.Word(start: 0.5, end: 0.98, text: "so")
        let tight = Trailer.snapIn(loud, first: first, previous: previous, floor: 0, threshold: -50)
        XCTAssertEqual(tight.fade, Trailer.fade)
        XCTAssertEqual(tight.at, 0.99, accuracy: 0.001)
        let floored = Trailer.snapIn(nil, first: first, previous: nil, floor: 0.95, threshold: -50)
        XCTAssertGreaterThanOrEqual(floored.at, 0.95)
    }

    func testCaptionsAreShortAndNeverCrossABite() {
        let (plan, _, _) = Self.talkPlan()
        let captions = Trailer.captions(for: plan.bites)
        XCTAssertFalse(captions.isEmpty)
        var spans: [ClosedRange<Double>] = []
        var at = 0.0
        for bite in plan.bites {
            spans.append(at...(at + bite.duration))
            at += bite.duration
        }
        for caption in captions {
            XCTAssertLessThanOrEqual(caption.text.split(separator: " ").count, 3, caption.text)
            XCTAssertGreaterThan(caption.end, caption.start)
            XCTAssertGreaterThanOrEqual(caption.start, spans[caption.bite].lowerBound - 1e-9, caption.text)
            XCTAssertLessThanOrEqual(caption.end, spans[caption.bite].upperBound + 1e-9, caption.text)
        }
        for (a, b) in zip(captions, captions.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start + 1e-9, "one at a time") }
        // A sentence end closes a caption early.
        let bite = Trailer.Bite(role: .hook, start: 0, end: 3, speechStart: 0.1, speechEnd: 2.5, fadeIn: 0, fadeOut: 0, text: "",
                                words: Self.words(["Stop.", "Start again now please."], from: 0.1, pause: 0.2), score: 0)
        XCTAssertEqual(Trailer.captions(for: [bite]).map(\.text), ["Stop.", "Start again now", "please."])
    }

    // MARK: Saving

    func testPlanRoundTripsInTakesJSON() throws {
        let (plan, _, _) = Self.talkPlan()
        var withMusic = plan
        withMusic.music = URL(fileURLWithPath: "/tmp/bed.m4a")
        withMusic.endCardText = "Full video out now"
        withMusic.made = [URL(fileURLWithPath: "/tmp/T (Trailer).mp4")]
        var take = ScriptLibrary.Take(file: URL(fileURLWithPath: "/tmp/take.mov"), recorded: Date(timeIntervalSince1970: 0), duration: 200)
        take.trailer = withMusic
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ScriptLibrary.Take.self, from: encoder.encode(take))
        XCTAssertEqual(decoded.trailer, withMusic)
        // Takes saved before trailers still load, and a plan missing its optional fields too.
        let old = #"{"id":"4E1A1B3C-0D7A-4F00-9A55-2B4C1D2E3F40","file":"file:///tmp/take.mov","recorded":"2026-01-01T00:00:00Z","duration":12,"best":false}"#
        XCTAssertNil(try decoder.decode(ScriptLibrary.Take.self, from: Data(old.utf8)).trailer)
        let bare = #"{"bites":[]}"#
        let minimal = try decoder.decode(Trailer.Plan.self, from: Data(bare.utf8))
        XCTAssertEqual(minimal.length, .short)
        XCTAssertNil(minimal.music)
    }

    // MARK: Title

    struct FakeTitles: TrailerTitleProvider {
        enum Behaviour { case unavailable, refuses, says(String), slow }
        let behaviour: Behaviour

        struct Refusal: Error {}

        func title(for text: String, language: String?) async throws -> String? {
            switch behaviour {
            case .unavailable: return nil
            case .refuses: throw Refusal()
            case .says(let answer): return answer
            case .slow:
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return "Too Late"
            }
        }
    }

    func testTitleFallsBackWhenTheModelCantHelp() async {
        let bites = Self.talkPlan().plan.bites
        let unavailable = await TrailerTitle.make(for: bites, fallback: "Week 5", provider: FakeTitles(behaviour: .unavailable))
        XCTAssertEqual(unavailable, TrailerTitle.Result(title: "Week 5", fromModel: false))
        let refused = await TrailerTitle.make(for: bites, fallback: "Week 5", provider: FakeTitles(behaviour: .refuses))
        XCTAssertEqual(refused, TrailerTitle.Result(title: "Week 5", fromModel: false))
        let apology = await TrailerTitle.make(for: bites, fallback: "Week 5",
                                              provider: FakeTitles(behaviour: .says("I'm sorry, but I can't help with that.")))
        XCTAssertEqual(apology.fromModel, false)
        let none = await TrailerTitle.make(for: bites, fallback: "Week 5", provider: nil)
        XCTAssertEqual(none.title, "Week 5")
        let started = Date()
        let slow = await TrailerTitle.make(for: bites, fallback: "Week 5", provider: FakeTitles(behaviour: .slow), timeout: 0.3)
        XCTAssertEqual(slow.title, "Week 5")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "never waits on a slow model")
        let good = await TrailerTitle.make(for: bites, fallback: "Week 5", provider: FakeTitles(behaviour: .says("Title: \"Finish What You Start.\"\nMore")))
        XCTAssertEqual(good, TrailerTitle.Result(title: "Finish What You Start", fromModel: true))
        XCTAssertEqual(TrailerTitle.clean(String(repeating: "word ", count: 30))?.count ?? 99, 59)
    }

    // MARK: Render

    func testDuckingIsThirteenDecibelsUnderSpeech() {
        let rate = TrailerRender.sampleRate
        let envelope = TrailerRender.duckEnvelope(count: Int(4 * rate), speech: [1.0...2.0])
        XCTAssertEqual(Double(envelope[Int(0.2 * rate)]), 1, accuracy: 1e-6)
        XCTAssertEqual(20 * log10(Double(envelope[Int(1.5 * rate)])), -13, accuracy: 0.01)
        XCTAssertEqual(Double(envelope[Int(3.5 * rate)]), 1, accuracy: 1e-6)
    }

    /// The generated movie (white flashes with tones at 0.5, 1.5, 2.5 and 3.5 s) cut into three
    /// bites out of order: the trailer is exactly the bites plus the end card, and every flash
    /// lands with its tone, in the composition and in the exported 16:9 and 9:16 files.
    func testTrailerMatchesThePlanAndStaysInSync() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TrailerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let take = try await CleanupTests.makeMovie(in: folder, flashes: [0.5, 1.5, 2.5, 3.5])
        func bite(_ role: Trailer.Role, _ start: Double, _ end: Double) -> Trailer.Bite {
            Trailer.Bite(role: role, start: start, end: end, speechStart: start + 0.05, speechEnd: end - 0.05, fadeIn: 0,
                         fadeOut: 0, text: "", words: [], score: 0)
        }
        let bites = [bite(.hook, 2.3, 2.9), bite(.point, 0.3, 0.8), bite(.payoff, 3.4, 3.9)]
        let expected = [0.2, 0.8, 1.2]
        let body = 1.6

        let voice = TrailerRender.voice(try await Finishing.readMono(take), bites: bites)
        XCTAssertEqual(Double(voice.count) / TrailerRender.sampleRate, body, accuracy: 1 / TrailerRender.sampleRate)
        let count = voice.count + Int(Trailer.endCard * TrailerRender.sampleRate)
        let mixed = TrailerRender.master(voice: voice, bed: nil, count: count)
        let audioURL = folder.appendingPathComponent("trailer.caf")
        try TrailerRender.writeStereo(left: mixed.left, right: mixed.right, to: audioURL)
        let composition = try await TrailerRender.composition(of: take, bites: bites, audio: audioURL, endCard: Trailer.endCard)
        let length = try await composition.load(.duration).seconds
        XCTAssertEqual(length, body + Trailer.endCard, accuracy: 1.0 / 30)
        let flashes = try await CleanupTests.flashes(in: composition).filter { $0 < body }
        let tones = CleanupTests.tones(in: mixed.left)
        XCTAssertEqual(flashes.count, 3, "\(flashes)")
        XCTAssertEqual(tones.count, 3, "\(tones)")
        for index in 0..<3 {
            XCTAssertEqual(flashes[index], expected[index], accuracy: 1.0 / 30)
            XCTAssertEqual(tones[index], expected[index], accuracy: 0.01)
        }

        for shape in [TrailerRender.Shape.landscape, .vertical(faceX: [0.5, 0.5, 0.5])] {
            let frame = try await TrailerRender.videoComposition(for: composition, shape: shape, bites: bites, captions: [],
                                                                 title: "A Title", line: "Full video out now")
            let output = folder.appendingPathComponent("out-\(shape.size.width).mp4")
            try await Finishing.export(composition, videoComposition: frame, to: output)
            let made = AVURLAsset(url: output)
            let madeLength = try await made.load(.duration).seconds
            XCTAssertEqual(madeLength, body + Trailer.endCard, accuracy: 0.05)
            let size = try await made.loadTracks(withMediaType: .video).first!.load(.naturalSize)
            XCTAssertEqual(size, shape.size)
            let madeFlashes = try await CleanupTests.flashes(in: made).filter { $0 < body }
            let madeTones = CleanupTests.tones(in: try await Finishing.readMono(made))
            XCTAssertEqual(madeFlashes.count, 3, "\(madeFlashes)")
            XCTAssertGreaterThanOrEqual(madeTones.count, 3, "\(madeTones)")
            for index in 0..<min(3, madeFlashes.count, madeTones.count) {
                XCTAssertEqual(madeFlashes[index], madeTones[index], accuracy: 1.0 / 30 + 0.01, "picture and sound together")
            }
        }
    }
}
