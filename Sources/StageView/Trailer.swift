import Foundation
import NaturalLanguage

/// Trailers, picked and cut on this Mac: a take's whole sentences (only from what Clean Up kept)
/// are scored on plain signals, then PodGlue's solo trailer rules put a hook, one to three points,
/// a payoff and maybe a close together at about 30 s (or 45 s). No model picks anything; Apple's
/// on-device model only suggests the title (TrailerTitle). Everything here is plain values: timed
/// words in, a plan of bites out. Nothing touches a file.
enum Trailer {
    enum Role: String, Codable, CaseIterable {
        case hook, point, payoff, close

        /// Roles never go backwards: a point never comes before the hook, a payoff never before a point.
        var rank: Int {
            switch self {
            case .hook: 0
            case .point: 1
            case .payoff: 2
            case .close: 3
            }
        }

        var title: String {
            switch self {
            case .hook: "Hook"
            case .point: "Point"
            case .payoff: "Payoff"
            case .close: "Close"
            }
        }
    }

    /// About 30 s or about 45 s, within 15% either way.
    enum Length: Int, Codable, CaseIterable {
        case short = 30
        case long = 45

        var target: Double { Double(rawValue) }
        var lower: Double { target * (1 - tolerance) }
        var upper: Double { target * (1 + tolerance) }
        var title: String { "\(rawValue) s" }
    }

    static let tolerance = 0.15
    /// Bites run 3 to 10 s, never over 15.
    static let minimumBite = 3.0
    static let preferredBite = 10.0
    static let maximumBite = 15.0
    /// Less whole-sentence speech than this and there's no trailer in the take.
    static let minimumSpeech = 25.0
    static let maximumAlternatives = 2
    /// How long the end card holds after the last bite.
    static let endCard = 2.6
    /// Bites start at least this far apart in the take.
    static let spacing = 15.0
    /// A close has to land (feeling, or a line that sums up), not just be near the end.
    static let closeMinimum = 1.4

    // MARK: Plan

    /// One stretch of the take in the trailer.
    struct Bite: Codable, Hashable {
        var role: Role
        /// Where the cut goes in and out, in take time (seconds), in the quiet around the words.
        var start: Double
        var end: Double
        /// The first word's start and the last word's end.
        var speechStart: Double
        var speechEnd: Double
        /// Fades at each edge (seconds): a cut that had to sit at a word boundary fades over 12 ms.
        var fadeIn: Double
        var fadeOut: Double
        var text: String
        /// The words shown as captions: only those spoken inside the cut.
        var words: [Cleanup.Word]
        var score: Double
        /// Other moments for this slot, cut the same way, for swapping in without asking anything.
        var alternatives: [Bite] = []

        var duration: Double { end - start }

        func overlaps(_ other: Bite) -> Bool { start < other.end && other.start < end }
    }

    /// A take's trailer, kept with it in takes.json (`trailer`, optional there).
    struct Plan: Codable, Hashable {
        var length: Length
        var bites: [Bite]
        var title: String
        /// The title came from Apple's on-device model (false: the script or take's own title, or typed).
        var titleFromModel: Bool
        /// The end card's line under the title ("" for none).
        var endCardText: String
        /// A music file on this Mac to play under the trailer, ducked under speech. Nil for none.
        var music: URL?
        /// What's worth saying about the plan (it runs long or short).
        var warnings: [String]
        /// The files made from it, once made.
        var made: [URL]?

        var total: Double { bites.reduce(0) { $0 + $1.duration } }
        var withinLength: Bool { total >= length.lower && total <= length.upper }

        init(length: Length, bites: [Bite], title: String, titleFromModel: Bool = false, endCardText: String = "",
             music: URL? = nil, warnings: [String] = [], made: [URL]? = nil) {
            self.length = length
            self.bites = bites
            self.title = title
            self.titleFromModel = titleFromModel
            self.endCardText = endCardText
            self.music = music
            self.warnings = warnings
            self.made = made
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            length = try container.decodeIfPresent(Length.self, forKey: .length) ?? .short
            bites = try container.decode([Bite].self, forKey: .bites)
            title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            titleFromModel = try container.decodeIfPresent(Bool.self, forKey: .titleFromModel) ?? false
            endCardText = try container.decodeIfPresent(String.self, forKey: .endCardText) ?? ""
            music = try container.decodeIfPresent(URL.self, forKey: .music)
            warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
            made = try container.decodeIfPresent([URL].self, forKey: .made)
        }

        // MARK: Editing (the review sheet)

        /// A bite can move up or down only where roles still never go backwards.
        func canMove(_ index: Int, by offset: Int) -> Bool {
            let target = index + offset
            guard bites.indices.contains(index), bites.indices.contains(target) else { return false }
            var moved = bites
            moved.swapAt(index, target)
            return Trailer.rolesInOrder(moved)
        }

        mutating func move(_ index: Int, by offset: Int) {
            guard canMove(index, by: offset) else { return }
            bites.swapAt(index, index + offset)
            refreshWarnings()
        }

        /// The hook and the last point stay: a trailer needs both.
        func canRemove(_ index: Int) -> Bool {
            guard bites.indices.contains(index) else { return false }
            let role = bites[index].role
            if role == .hook { return false }
            if role == .point { return bites.filter { $0.role == .point }.count > 1 }
            return true
        }

        mutating func remove(_ index: Int) {
            guard canRemove(index) else { return }
            bites.remove(at: index)
            refreshWarnings()
        }

        /// The next alternative that doesn't overlap another bite, or nil.
        func nextAlternative(_ index: Int) -> Int? {
            guard bites.indices.contains(index) else { return nil }
            let others = bites.indices.filter { $0 != index }.map { bites[$0] }
            return bites[index].alternatives.firstIndex { alternative in !others.contains { $0.overlaps(alternative) } }
        }

        /// Swaps a bite for the next alternative for its slot. The one swapped out goes to the end of
        /// the alternatives, so swapping again cycles back to it.
        mutating func swap(_ index: Int) {
            guard let next = nextAlternative(index) else { return }
            var current = bites[index]
            var chosen = current.alternatives.remove(at: next)
            let rest = current.alternatives
            current.alternatives = []
            chosen.role = current.role
            chosen.alternatives = rest + [current]
            bites[index] = chosen
            refreshWarnings()
        }

        mutating func refreshWarnings() {
            warnings = Trailer.lengthWarnings(total: total, length: length)
        }
    }

    static func rolesInOrder(_ bites: [Bite]) -> Bool {
        zip(bites, bites.dropFirst()).allSatisfy { $0.role.rank <= $1.role.rank }
    }

    static func lengthWarnings(total: Double, length: Length) -> [String] {
        if total > length.upper {
            return ["It runs \(Cleanup.seconds(total)), longer than the \(Cleanup.seconds(length.upper)) a \(length.title) trailer allows. Remove a bite."]
        }
        if total < length.lower {
            return ["It runs \(Cleanup.seconds(total)), shorter than the \(Cleanup.seconds(length.lower)) a \(length.title) trailer aims for. That's fine: nothing is stretched to fill it."]
        }
        return []
    }

    // MARK: Words

    /// Number pieces the transcriber split ("15" + ",000", "40" + "%") become one word, as long as
    /// they're said close together.
    static func mergeNumbers(_ words: [Cleanup.Word]) -> [Cleanup.Word] {
        var merged: [Cleanup.Word] = []
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespaces)
            if let last = merged.last, word.start - last.end <= 0.25, let joined = numberJoin(last.text, text) {
                merged[merged.count - 1] = Cleanup.Word(start: last.start, end: max(last.end, word.end), text: joined)
            } else {
                merged.append(Cleanup.Word(start: word.start, end: word.end, text: text))
            }
        }
        return merged
    }

    /// How a piece joins the number before it, or nil when it's a word of its own (PodGlue's rule).
    static func numberJoin(_ previous: String, _ next: String) -> String? {
        func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        // "15" + ",000," / "1" + ".5": a separator and digits glued to a number.
        if matches(previous, #"\d$"#), matches(next, #"^[,.]\d"#) { return previous + next }
        // "15," + "000": the separator stayed on the left. Only a real digit group on the left:
        // "2019," + "300" is a year and a count.
        if matches(previous, #"(^|[^\d,])\d{1,3}(,\d{3})*,$"#), matches(next, #"^\d{3}([,.]\d{3})*[,.!?;:]?$"#) {
            return previous + next
        }
        // "40" + "%".
        if matches(previous, #"\d$"#), matches(next, #"^%[,.!?;:]?$"#) { return previous + next }
        return nil
    }

    /// A word as it's compared: letters and digits only, lower case ("Don't," is "dont").
    static func token(_ text: String) -> String { PrompterScript.normalize(text) }

    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]* "))
        return trimmed.last.map { ".!?؟…".contains($0) } ?? false
    }

    // MARK: Sentences

    struct Sentence: Hashable {
        /// Indices into the merged words.
        var first: Int
        var last: Int
        var start: Double
        var end: Double
        var text: String
        /// Which kept part of the take it's in.
        var part: Int
    }

    /// Whole sentences, by the words' own punctuation, each inside one kept part of the take (a
    /// sentence that runs across a cut is left out). A sentence said again later (the same words,
    /// near enough) is left out too: the later read is the one that's kept.
    static func sentences(words: [Cleanup.Word], kept: [ClosedRange<Double>]) -> [Sentence] {
        func part(of word: Cleanup.Word) -> Int? {
            kept.firstIndex { word.start >= $0.lowerBound - 0.02 && word.end <= $0.upperBound + 0.02 }
        }
        var sentences: [Sentence] = []
        var first: Int?
        var currentPart: Int?
        var broken = false
        func close(_ last: Int) {
            defer { first = nil; currentPart = nil; broken = false }
            guard let start = first, let part = currentPart, !broken, start <= last else { return }
            let text = words[start...last].map(\.text).joined(separator: " ")
            sentences.append(Sentence(first: start, last: last, start: words[start].start, end: words[last].end, text: text, part: part))
        }
        for index in words.indices {
            let word = words[index]
            let wordPart = part(of: word)
            if first == nil {
                first = index
                currentPart = wordPart
                broken = wordPart == nil
            } else if wordPart != currentPart {
                // A cut inside the sentence: the whole sentence goes.
                broken = true
            }
            if endsSentence(word.text) { close(index) }
        }
        // The last words, if they never end a sentence, aren't a whole sentence.
        return removeRepeats(sentences, words: words)
    }

    /// Drops a sentence when one soon after says most of the same words (a line read again that
    /// Clean Up didn't cut, or a take without a script).
    static func removeRepeats(_ sentences: [Sentence], words: [Cleanup.Word], window: Double = 90) -> [Sentence] {
        let tokens = sentences.map { sentence in words[sentence.first...sentence.last].map { token($0.text) }.filter { !$0.isEmpty } }
        return sentences.indices.filter { index in
            let mine = tokens[index]
            guard mine.count >= 3 else { return true }
            let set = Set(mine)
            for later in sentences.indices where later > index {
                guard sentences[later].start - sentences[index].end <= window else { break }
                let shared = set.intersection(tokens[later]).count
                if Double(shared) / Double(set.count) >= 0.7, tokens[later].count >= mine.count - 1 { return false }
            }
            return true
        }
        .map { sentences[$0] }
    }

    // MARK: Candidates

    /// A stretch of one to three whole sentences that could be a bite.
    struct Candidate: Hashable {
        var first: Int
        var last: Int
        var start: Double
        var end: Double
        var text: String
        /// How far into the take (0 to 1).
        var position: Double
        /// Starts without leaning on what came before ("And", "So", "It", "That").
        var standalone: Bool
        var scores: [Role: Double]

        var duration: Double { end - start }
        func overlaps(_ other: Candidate) -> Bool { start < other.end + 0.3 && other.start < end + 0.3 }
    }

    struct Candidates {
        var words: [Cleanup.Word]
        var sentences: [Sentence]
        var candidates: [Candidate]
        /// Seconds of whole sentences in the kept parts.
        var speech: Double

        var tooShort: Bool { speech < Trailer.minimumSpeech }
    }

    /// Candidates from a take's timed words, only inside Clean Up's kept parts (`kept`, take time),
    /// never across a cut. `sentiment` scores a sentence -1 to 1 (NaturalLanguage by default).
    static func candidates(words raw: [Cleanup.Word], kept: [ClosedRange<Double>], duration: Double,
                           sentiment: (String) -> Double = Trailer.sentiment) -> Candidates {
        let words = mergeNumbers(raw.filter { $0.end >= $0.start && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.start < $1.start })
        let sentences = sentences(words: words, kept: kept)
        let speech = sentences.reduce(0) { $0 + ($1.end - $1.start) }
        var candidates: [Candidate] = []
        for (index, sentence) in sentences.enumerated() {
            var last = index
            while last < sentences.count, last - index < 3 {
                let window = sentences[index...last]
                // Only sentences said one after another, in the same kept part.
                if last > index {
                    let previous = sentences[last - 1], next = sentences[last]
                    guard next.part == sentence.part, next.first == previous.last + 1, next.start - previous.end < 1.2 else { break }
                }
                let start = sentence.start, end = sentences[last].end
                if end - start > maximumBite { break }
                if end - start >= minimumBite {
                    let text = window.map(\.text).joined(separator: " ")
                    candidates.append(score(Candidate(first: sentence.first, last: sentences[last].last, start: start, end: end,
                                                      text: text, position: duration > 0 ? (start + end) / 2 / duration : 0,
                                                      standalone: true, scores: [:]),
                                            sentenceCount: window.count, sentiment: sentiment(text),
                                            followsQuestion: index > 0 && sentences[index - 1].last + 1 == sentence.first
                                                && isQuestion(sentences[index - 1].text) && isQuestion(sentence.text),
                                            openingWords: sentence.text.split(whereSeparator: \.isWhitespace).count))
                }
                last += 1
            }
        }
        return Candidates(words: words, sentences: sentences, candidates: candidates, speech: speech)
    }

    static func sentiment(_ text: String) -> Double {
        let tagger = NLTagger(tagSchemes: [.sentimentScore])
        tagger.string = text
        let (tag, _) = tagger.tag(at: text.startIndex, unit: .paragraph, scheme: .sentimentScore)
        return tag.flatMap { Double($0.rawValue) } ?? 0
    }

    // Words that lean on what came before, at the start of a bite.
    private static let leadingConnectives: Set<String> = [
        "and", "so", "but", "because", "or", "then", "also", "plus", "which", "anyway", "cause", "though", "although",
        "well", "okay", "ok", "yeah", "um", "uh", "like",
    ]
    private static let backReferences: Set<String> = [
        "it", "its", "they", "theyre", "them", "that", "thats", "this", "these", "those", "he", "hes", "she", "shes",
        "there", "theres", "both", "another",
    ]
    private static let hookWords: Set<String> = [
        "you", "your", "youre", "never", "nobody", "everyone", "everybody", "secret", "truth", "mistake", "wrong", "why",
        "how", "what", "imagine", "stop", "problem", "most", "people", "nobody", "lie", "biggest", "worst", "best",
        "first", "real", "actually", "afraid", "fear", "want",
    ]
    private static let payoffPhrases: [[String]] = [
        ["thats", "why"], ["the", "lesson"], ["the", "truth", "is"], ["what", "i", "learned"], ["i", "learned"],
        ["the", "point", "is"], ["in", "the", "end"], ["thats", "when"], ["if", "you"], ["remember"], ["the", "answer"],
        ["what", "matters"], ["the", "real"], ["so", "if"], ["thats", "the"], ["it", "turns", "out"], ["finally"],
        ["now", "i"], ["today", "i"], ["start"], ["dont", "wait"], ["you", "can"],
    ]
    /// Asking for something ("subscribe", "thanks for watching", "link below"): never trailer material.
    private static let callsToAction: [[String]] = [
        ["subscribe"], ["thanks", "for", "watching"], ["thank", "you", "for", "watching"], ["see", "you", "in", "the", "next"],
        ["see", "you", "next"], ["link", "below"], ["in", "the", "description"], ["comment", "below"], ["let", "me", "know"],
        ["series", "is", "at"], ["follow", "me"], ["hit", "the"], ["like", "and"],
    ]
    private static let fillerWords: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "ah", "hmm", "like", "basically", "kinda"]
    /// "I", "I'm", "I've": capitalised, but not names.
    private static let selfWords: Set<String> = ["i", "im", "ive", "ill", "id"]
    private static let numberWords: Set<String> = [
        "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "fifteen", "twenty",
        "thirty", "fifty", "hundred", "thousand", "million", "billion", "half", "percent", "dozen",
    ]

    private static func contains(_ tokens: [String], _ phrase: [String]) -> Bool {
        guard phrase.count <= tokens.count else { return false }
        return (0...(tokens.count - phrase.count)).contains { start in phrase.indices.allSatisfy { tokens[start + $0] == phrase[$0] } }
    }

    /// The signals, in plain numbers. Every role shares the base (feeling, numbers and names, a good
    /// length, standing alone); each adds its own.
    static func isQuestion(_ text: String) -> Bool {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)] ")).last.map { "?؟".contains($0) } ?? false
    }

    /// `followsQuestion`: the bite opens on a question straight after another one (the middle of a
    /// list of questions, which needs what came before). `openingWords`: its first sentence's length.
    static func score(_ candidate: Candidate, sentenceCount: Int, sentiment: Double, followsQuestion: Bool = false,
                      openingWords: Int = 10) -> Candidate {
        var candidate = candidate
        let rawWords = candidate.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let tokens = rawWords.map(token).filter { !$0.isEmpty }
        let first = tokens.first ?? ""
        // "That's why..." and "So if you..." lean on what came before, which is what a payoff does.
        let opensPayoff = payoffPhrases.contains { $0.count > 1 && tokens.starts(with: $0) }
        let leans = leadingConnectives.contains(first) && !opensPayoff
        let refers = backReferences.contains(first) && !opensPayoff
        candidate.standalone = !leans && !refers && !followsQuestion

        var base = 0.0
        base += min(1, abs(sentiment)) * 1.5
        if rawWords.contains(where: { $0.contains(where: \.isNumber) }) || tokens.contains(where: numberWords.contains) { base += 0.5 }
        // Names: capitalised words that don't start a sentence (and aren't "I").
        var names = 0
        for (index, word) in rawWords.enumerated() where index > 0 && !endsSentence(rawWords[index - 1]) {
            if let letter = word.first, letter.isUppercase, !selfWords.contains(token(word)) { names += 1 }
        }
        base += min(0.9, Double(names) * 0.3)
        let duration = candidate.duration
        if duration >= 4, duration <= preferredBite { base += 0.5 } else if duration > preferredBite { base -= (duration - preferredBite) * 0.15 }
        base -= Double(tokens.filter(fillerWords.contains).count) * 0.3
        if tokens.count < 6 { base -= 0.5 }
        if sentenceCount > 1 { base -= 0.3 * Double(sentenceCount - 1) }
        if leans { base -= 2 }
        if refers { base -= 1.5 }
        if followsQuestion { base -= 1.5 }
        // A few words, then another sentence ("The reason we stopped. Well, ..."): a fragment, not a start.
        if sentenceCount > 1, openingWords < 5 { base -= 0.5 }

        if callsToAction.contains(where: { contains(tokens, $0) }) { base -= 3 }

        let hookHits = Set(tokens.filter(hookWords.contains)).count
        let questions = candidate.text.filter { $0 == "?" || $0 == "؟" }.count
        let endsAsking = candidate.text.trimmingCharacters(in: .whitespaces).last.map { "?؟".contains($0) } ?? false
        let addressed = tokens.contains("you") || tokens.contains("your")
        var hook = base + min(1.5, Double(hookHits) * 0.4)
        // One question, to the viewer, is a hook; a string of them is the middle of a story.
        if questions == 1, endsAsking { hook += addressed ? 1 : 0.4 } else if questions > 1 { hook -= 0.5 * Double(questions - 1) }
        // A hook lands in a breath: short, complete, one thought.
        if duration > 8 { hook -= (duration - 8) * 0.2 }
        if sentenceCount > 1 { hook -= 0.6 * Double(sentenceCount - 1) }
        let payoffHits = payoffPhrases.filter { contains(tokens, $0) }.count
        let payoff = base + min(1.5, Double(payoffHits) * 0.6) + candidate.position * 1.0
        // The close: a short line from the end of the talk that lands (not a sign-off).
        var close = base + (duration <= 7 ? 0.5 : 0) + min(1, Double(payoffHits) * 0.5)
        if candidate.position < 0.85 { close = -10 }
        // A point is a key idea: strong, plain words help it a little too.
        let point = base + min(0.6, Double(hookHits) * 0.2)
        candidate.scores = [.hook: hook, .point: point, .payoff: payoff, .close: close]
        return candidate
    }

    // MARK: Cutting

    /// The take's loudness every 20 ms, dBFS, for putting cuts in the quiet.
    struct Frames {
        static let hop = 0.02
        let db: [Double]

        init(db: [Double]) { self.db = db }

        init(samples: [Float], sampleRate: Double) {
            let size = max(1, Int((Self.hop * sampleRate).rounded()))
            var db: [Double] = []
            db.reserveCapacity(samples.count / size)
            var start = 0
            while start + size <= samples.count {
                var sum: Float = 0
                for i in start..<(start + size) { sum += samples[i] * samples[i] }
                let rms = Double((sum / Float(size)).squareRoot())
                db.append(rms > 0 ? max(-120, 20 * log10(rms)) : -120)
                start += size
            }
            self.db = db
        }

        func frames(from: Double, to: Double) -> ArraySlice<Double> {
            let lo = max(0, min(db.count, Int(from / Self.hop))), hi = max(lo, min(db.count, Int(to / Self.hop)))
            return db[lo..<hi]
        }

        /// Quiet is 10 dB over the window's floor (its 10th percentile), never louder than -30 dBFS
        /// and never stricter than -50: a noisy room still has gaps, a clean one isn't held to zero.
        static func threshold(_ frames: ArraySlice<Double>) -> Double {
            guard !frames.isEmpty else { return -50 }
            let sorted = frames.sorted()
            return min(-30, max(-50, sorted[Int(Double(sorted.count) * 0.1)] + 10))
        }

        /// Quiet runs of at least `minimum` seconds between `from` and `to`, judged against `threshold`.
        func quietRuns(from: Double, to: Double, threshold: Double, minimum: Double = 0.15) -> [ClosedRange<Double>] {
            let lo = max(0, Int((from / Self.hop).rounded(.up))), hi = min(db.count, Int(to / Self.hop))
            guard lo < hi else { return [] }
            var runs: [ClosedRange<Double>] = []
            var open: Int?
            for index in lo...hi {
                let quiet = index < hi && db[index] <= threshold
                if quiet, open == nil { open = index }
                if !quiet, let start = open {
                    if Double(index - start) * Self.hop >= minimum - 1e-9 { runs.append(Double(start) * Self.hop...Double(index) * Self.hop) }
                    open = nil
                }
            }
            return runs
        }
    }

    struct Snap: Equatable {
        var at: Double
        var fade: Double
    }

    static let lead = 0.1, tail = 0.15, fade = 0.012, search = 1.0

    /// The in-point: in the quiet that ends nearest the first word, 100 ms before it speaks, never
    /// back past the middle of the word before or out of the kept part. Without quiet (the words
    /// run together), at the word boundary with a 12 ms fade.
    static func snapIn(_ frames: Frames?, first: Cleanup.Word, previous: Cleanup.Word?, floor: Double, threshold: Double) -> Snap {
        let lo = max(previous.map { ($0.start + $0.end) / 2 } ?? 0, first.start - search, 0, floor)
        let hi = first.start + tail
        if let frames {
            let runs = frames.quietRuns(from: lo, to: hi, threshold: threshold)
            if let best = runs.min(by: { abs($0.upperBound - first.start) < abs($1.upperBound - first.start) }) {
                return Snap(at: max(best.lowerBound, min(best.upperBound, first.start) - lead), fade: 0)
            }
        }
        let at: Double
        if let previous, first.start - previous.end <= 2 * lead {
            at = min(first.start, max(previous.end, (previous.end + first.start) / 2))
        } else {
            at = first.start - lead
        }
        return Snap(at: max(at, floor, 0), fade: fade)
    }

    /// The out-point: in the quiet that starts nearest the last word, 150 ms after it, never past
    /// the middle of the next word or out of the kept part. Otherwise the boundary with a fade.
    static func snapOut(_ frames: Frames?, last: Cleanup.Word, next: Cleanup.Word?, ceiling: Double, threshold: Double) -> Snap {
        let hi = min(last.end + search, next.map { ($0.start + $0.end) / 2 } ?? .infinity, ceiling)
        let lo = last.end - tail
        if let frames {
            let runs = frames.quietRuns(from: lo, to: hi, threshold: threshold)
            if let best = runs.min(by: { abs($0.lowerBound - last.end) < abs($1.lowerBound - last.end) }) {
                return Snap(at: min(best.upperBound, max(best.lowerBound, last.end) + tail), fade: 0)
            }
        }
        let at: Double
        if let next, next.start - last.end <= 2 * tail {
            at = max(last.end, min(next.start, (last.end + next.start) / 2))
        } else {
            at = last.end + tail
        }
        return Snap(at: min(at, ceiling), fade: fade)
    }

    /// A candidate cut as a bite: cut points in the quiet, caption words inside them.
    static func bite(_ candidate: Candidate, role: Role, words: [Cleanup.Word], kept: [ClosedRange<Double>],
                     duration: Double, frames: Frames?) -> Bite {
        let first = words[candidate.first], last = words[candidate.last]
        let part = kept.first { first.start >= $0.lowerBound - 0.02 && last.end <= $0.upperBound + 0.02 } ?? 0...duration
        let floor = max(0, part.lowerBound), ceiling = min(duration, part.upperBound)
        let threshold = frames.map { Frames.threshold($0.frames(from: first.start - search, to: last.end + search)) } ?? -50
        let previous = candidate.first > 0 ? words[candidate.first - 1] : nil
        let next = candidate.last + 1 < words.count ? words[candidate.last + 1] : nil
        let snapIn = snapIn(frames, first: first, previous: previous, floor: floor, threshold: threshold)
        let snapOut = snapOut(frames, last: last, next: next, ceiling: ceiling, threshold: threshold)
        let start = snapIn.at, end = max(snapOut.at, start + 0.1)
        let captions = words[candidate.first...candidate.last].filter { $0.start <= end - 0.08 && $0.end <= end + 0.05 && $0.end > start }
        return Bite(role: role, start: start, end: end, speechStart: first.start, speechEnd: last.end,
                    fadeIn: snapIn.fade, fadeOut: snapOut.fade, text: candidate.text, words: Array(captions),
                    score: candidate.scores[role] ?? 0)
    }

    // MARK: Planning

    enum Outcome {
        case plan(Plan)
        /// Not enough whole sentences to make a trailer from.
        case tooShort(speech: Double)
    }

    /// Builds the trailer by PodGlue's solo rules: a hook, one to three points, a payoff (from the
    /// later part of the take when there's one there) and a close when the take has one; roles never
    /// go backwards; the total about `length`, within 15%, dropping optional bites to fit and never
    /// padding. Keeps up to two alternatives per bite. The same input always gives the same plan.
    static func plan(_ input: Candidates, kept: [ClosedRange<Double>], duration: Double, length: Length,
                     frames: Frames?, title: String) -> Outcome {
        guard !input.tooShort else { return .tooShort(speech: input.speech) }
        let words = input.words
        func make(_ candidate: Candidate, _ role: Role) -> Bite {
            bite(candidate, role: role, words: words, kept: kept, duration: duration, frames: frames)
        }
        // Standalone candidates first; the rest only when there's nothing else.
        let standalone = input.candidates.filter(\.standalone)
        let pool = standalone.isEmpty ? input.candidates : standalone
        func ranked(_ role: Role, _ candidates: [Candidate]) -> [Candidate] {
            candidates.sorted {
                let a = $0.scores[role] ?? 0, b = $1.scores[role] ?? 0
                return a != b ? a > b : $0.start < $1.start
            }
        }
        var chosen: [(candidate: Candidate, role: Role)] = []
        // Bites come from different moments: at least 15 s apart, so the trailer covers the talk.
        func free(_ candidate: Candidate) -> Bool {
            !chosen.contains { $0.candidate.overlaps(candidate) || abs($0.candidate.start - candidate.start) < spacing }
        }
        var total: Double { chosen.reduce(0) { $0 + make($1.candidate, $1.role).duration } }

        // The hook: short and strong.
        let hooks = ranked(.hook, pool.filter { $0.duration <= preferredBite }).nilIfEmpty ?? ranked(.hook, pool)
        guard let hook = hooks.first else { return .tooShort(speech: input.speech) }
        chosen.append((hook, .hook))

        // The payoff, from the second half of the take when it has one there.
        let late = pool.filter { $0.position >= 0.5 && $0.duration <= preferredBite }
        let payoffs = ranked(.payoff, late.isEmpty ? pool : late)
        if let payoff = payoffs.first(where: free) { chosen.append((payoff, .payoff)) }

        // Points, best first, while they fit; stop once the trailer is about long enough.
        let points = ranked(.point, pool.filter { $0.duration <= preferredBite }) + ranked(.point, pool.filter { $0.duration > preferredBite })
        var pointCount = 0
        for candidate in points where pointCount < 3 && free(candidate) {
            if pointCount > 0, total >= length.target * 0.95 { break }
            let bite = make(candidate, .point)
            guard total + bite.duration <= length.upper || pointCount == 0 else { continue }
            chosen.append((candidate, .point))
            pointCount += 1
        }

        // A close last, only from the end of the talk, and only when there's room for it.
        let closes = ranked(.close, pool.filter { ($0.scores[.close] ?? -10) >= closeMinimum })
        if total < length.target * 0.95, let close = closes.first(where: free), total + make(close, .close).duration <= length.upper {
            chosen.append((close, .close))
        }

        // The 45 s trailer has the same roles, so its points and payoff carry on into the sentence
        // that follows them (whole sentences, up to 12 s a bite) while it's short of its length.
        if length == .long {
            for index in chosen.indices.sorted(by: { chosen[$0].role == .payoff && chosen[$1].role != .payoff }) {
                guard total < length.target * 0.95, chosen[index].role != .hook else { continue }
                let current = chosen[index].candidate
                let others = chosen.indices.filter { $0 != index }.map { chosen[$0].candidate }
                let longer = input.candidates.filter { candidate in
                    candidate.first == current.first && candidate.last > current.last && candidate.duration <= 12
                        && !others.contains { $0.overlaps(candidate) }
                }
                .sorted { $0.last > $1.last }
                for candidate in longer {
                    let grown = total - make(current, chosen[index].role).duration + make(candidate, chosen[index].role).duration
                    if grown <= length.upper {
                        var scored = candidate
                        scored.scores = current.scores
                        chosen[index].candidate = scored
                        break
                    }
                }
            }
        }

        // Too long: drop optional bites (close, then points beyond the first, then the payoff).
        for role in [Role.close, .point, .payoff] {
            while total > length.upper {
                let ofRole = chosen.indices.filter { chosen[$0].role == role }
                guard let last = ofRole.min(by: { (chosen[$0].candidate.scores[role] ?? 0) < (chosen[$1].candidate.scores[role] ?? 0) }),
                      role != .point || ofRole.count > 1 else { break }
                chosen.remove(at: last)
            }
        }

        // Trailer order: hook, the points as they come in the take, payoff, close.
        let ordered = chosen.sorted {
            $0.role.rank != $1.role.rank ? $0.role.rank < $1.role.rank : $0.candidate.start < $1.candidate.start
        }
        var bites = ordered.map { make($0.candidate, $0.role) }

        // Alternatives: the next best for each slot that don't overlap anything in the trailer.
        let used = ordered.map(\.candidate)
        for index in bites.indices {
            let role = bites[index].role
            let source: [Candidate]
            switch role {
            case .hook: source = hooks
            case .payoff: source = payoffs
            case .close: source = closes
            case .point: source = points
            }
            var alternatives: [Candidate] = []
            for candidate in source where alternatives.count < maximumAlternatives {
                guard !used.contains(where: { $0.overlaps(candidate) }), !alternatives.contains(where: { $0.overlaps(candidate) }) else { continue }
                alternatives.append(candidate)
            }
            bites[index].alternatives = alternatives.map { make($0, role) }
        }

        var plan = Plan(length: length, bites: bites, title: title)
        plan.refreshWarnings()
        return .plan(plan)
    }

    /// The same plan at another length, keeping the title, end card and music.
    static func replan(_ plan: Plan, input: Candidates, kept: [ClosedRange<Double>], duration: Double, length: Length,
                       frames: Frames?) -> Plan {
        guard case .plan(var fresh) = Trailer.plan(input, kept: kept, duration: duration, length: length, frames: frames,
                                                    title: plan.title) else { return plan }
        fresh.titleFromModel = plan.titleFromModel
        fresh.endCardText = plan.endCardText
        fresh.music = plan.music
        return fresh
    }

    // MARK: Captions

    struct Caption: Equatable {
        /// Trailer time (seconds).
        var start: Double
        var end: Double
        var text: String
        /// Which bite it belongs to.
        var bite: Int
    }

    /// Short-clip captions: at most three words, a new one after a 350 ms gap or punctuation, held at
    /// most 600 ms past the last word, and never past the end of its bite.
    static func captions(for bites: [Bite]) -> [Caption] {
        var captions: [Caption] = []
        var at = 0.0
        for (index, bite) in bites.enumerated() {
            let biteEnd = at + bite.duration
            let words = bite.words.map { (start: $0.start - bite.start + at, end: $0.end - bite.start + at, text: $0.text) }
            var groups: [[(start: Double, end: Double, text: String)]] = []
            var current: [(start: Double, end: Double, text: String)] = []
            for (position, word) in words.enumerated() {
                current.append(word)
                let next = position + 1 < words.count ? words[position + 1] : nil
                let punctuated = word.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]")).last.map { ".,?!;:".contains($0) } ?? false
                if next == nil || current.count >= 3 || punctuated || (next!.start - word.end) > 0.35 {
                    groups.append(current)
                    current = []
                }
            }
            for (position, group) in groups.enumerated() {
                guard let first = group.first, let last = group.last else { continue }
                let from = min(max(at, first.start - 0.04), biteEnd)
                let nextFrom = position + 1 < groups.count ? max(at, groups[position + 1][0].start - 0.04) : .infinity
                let until = min(nextFrom, last.end + 0.6, biteEnd)
                guard until > from else { continue }
                captions.append(Caption(start: from, end: until, text: group.map(\.text).joined(separator: " "), bite: index))
            }
            at = biteEnd
        }
        return captions
    }
}

private extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
