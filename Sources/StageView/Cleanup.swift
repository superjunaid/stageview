import Foundation

/// Clean Up: finds the mistakes in a take read from a script (lines read again, false starts,
/// asides that aren't in the script, long pauses) and proposes cuts, so Finishing makes the
/// finished file from what's left. Everything here is plain values: the transcript's timed words
/// and the script in, a plan of cuts out. Nothing touches a file.
enum Cleanup {
    /// One word heard in the take, in take time (seconds).
    struct Word: Codable, Hashable {
        var start: Double
        var end: Double
        var text: String
    }

    enum Kind: String, Codable, CaseIterable {
        case retake, falseStart, offScript, pause

        var title: String {
            switch self {
            case .retake: "Repeated line"
            case .falseStart: "False start"
            case .offScript: "Not in the script"
            case .pause: "Long pause"
            }
        }
    }

    /// A stretch of the take to leave out.
    struct Cut: Codable, Hashable, Identifiable {
        var id: Int
        var start: Double
        var end: Double
        var kind: Kind
        /// Why, in plain words ("Repeated line: kept your second read").
        var reason: String
        /// 0 to 1: how sure the planner is that this is a mistake.
        var confidence: Double
        /// The words cut out ("" for a pause), and the kept words on either side, for review.
        var removed: String
        var before: String
        var after: String
        /// Whether the cut is made. Unsure cuts are proposed but start off.
        var apply: Bool

        var duration: Double { end - start }
    }

    /// The cuts proposed for one take, kept with it in takes.json (every field past `cuts` is
    /// optional there, so plans from older versions still load).
    struct Plan: Codable, Hashable {
        /// The take's length when it was planned.
        var duration: Double
        var cuts: [Cut]
        /// Why nothing was proposed, or anything else worth saying about the plan.
        var note: String?
        /// Looked over in Clean Up (Finish with these cuts).
        var reviewed: Bool = false
        /// Made and used without review, when starring finishes the take straight away.
        var automatic: Bool = false
        /// How many cuts the finished file was made with, once it's finished.
        var finishedCuts: Int?

        var applied: [Cut] { cuts.filter(\.apply) }

        /// The parts of the take that stay, in order.
        var kept: [ClosedRange<Double>] { Cleanup.keptSegments(cutting: applied.map { $0.start...$0.end }, duration: duration) }

        var removedSeconds: Double { duration - Cleanup.length(of: kept) }

        /// "Found 4 mistakes and 2 long pauses, 38 s shorter".
        var summary: String {
            let mistakes = applied.filter { $0.kind != .pause }.count
            let pauses = applied.filter { $0.kind == .pause }.count
            guard mistakes + pauses > 0 else {
                return cuts.isEmpty ? "No mistakes found" : "No cuts chosen"
            }
            var parts: [String] = []
            if mistakes > 0 { parts.append("\(mistakes) mistake\(mistakes == 1 ? "" : "s")") }
            if pauses > 0 { parts.append("\(pauses) long pause\(pauses == 1 ? "" : "s")") }
            return "Found \(parts.joined(separator: " and ")), \(Cleanup.seconds(removedSeconds)) shorter"
        }

        init(duration: Double, cuts: [Cut], note: String? = nil) {
            self.duration = duration
            self.cuts = cuts
            self.note = note
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            duration = try container.decode(Double.self, forKey: .duration)
            cuts = try container.decode([Cut].self, forKey: .cuts)
            note = try container.decodeIfPresent(String.self, forKey: .note)
            reviewed = try container.decodeIfPresent(Bool.self, forKey: .reviewed) ?? false
            automatic = try container.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
            finishedCuts = try container.decodeIfPresent(Int.self, forKey: .finishedCuts)
        }
    }

    /// The planner's knobs. The defaults suit a host reading to a prompter.
    struct Settings {
        /// Silences longer than this between kept words are shortened...
        var pauseLimit = 1.2
        /// ...to this.
        var pauseTarget = 0.5
        /// Room left around kept words at a cut, so no word is clipped.
        var padding = 0.08
        /// Words that aren't in the script, for longer than this, between script reads.
        var offScriptMinimum = 1.5
        /// Below this share of words matching the script, the take is mostly off-script and
        /// nothing is proposed.
        var minimumMatched = 0.5
        /// Unsure cuts start off (unticked) below this confidence.
        var applyThreshold = 0.6
    }

    // MARK: Planning

    /// Proposes cuts for a take read from `script`. `words` is the take's transcript with timings;
    /// `duration` the take's length.
    /// `levels`, when given, is the take's sound: cut edges move off sound the transcript's word
    /// times missed (word endings run on a little), and a pause that isn't quiet isn't cut.
    static func plan(script: PrompterScript, words rawWords: [Word], duration: Double,
                     settings: Settings = Settings(), levels: Levels? = nil) -> Plan {
        let words = rawWords.filter { $0.end >= $0.start && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.start < $1.start }
        let scriptWords = script.spoken.map(canonical)
        guard !words.isEmpty else { return Plan(duration: duration, cuts: [], note: "No words were heard in this take.") }
        guard !scriptWords.isEmpty else { return Plan(duration: duration, cuts: [], note: "The script has nothing to read.") }

        let tokens = words.map { canonical($0.text) }
        let filler = tokens.map { $0.isEmpty || fillers.contains($0) }
        var alignment = align(tokens, filler: filler, to: scriptWords)

        let spoken = filler.filter { !$0 }.count
        let matchedCount = alignment.matched.compactMap { $0 }.count
        let share = spoken == 0 ? 0 : Double(matchedCount) / Double(spoken)
        guard share >= settings.minimumMatched, matchedCount >= 3 else {
            return Plan(duration: duration, cuts: [],
                        note: "Most of this take isn't the script (\(Int((share * 100).rounded()))% of the words match), so nothing was cut. Ad-libs are kept.")
        }

        let sentences = sentenceRanges(script)
        var cut = [Bool](repeating: false, count: words.count)
        var groups: [Group] = []
        findRetakes(alignment, words: words, sentences: sentences, cut: &cut, groups: &groups)
        findRedos(&alignment, words: words, filler: filler, script: scriptWords, sentences: sentences,
                  cut: &cut, groups: &groups)
        findFalseStarts(alignment, words: words, filler: filler, script: scriptWords, sentences: sentences,
                        cut: &cut, groups: &groups)
        var cuts = groups.map { wordCut(for: $0, words: words, cut: cut, duration: duration, settings: settings) }
        cuts += offScriptCuts(alignment, words: words, filler: filler, cut: &cut, duration: duration, settings: settings)
        cuts += pauseCuts(words: words, cut: cut, settings: settings)
        if let levels { cuts = cuts.compactMap { levels.refine($0, words: words) } }
        cuts = merge(cuts.filter { $0.end - $0.start > 0.02 }, words: words)
        for index in cuts.indices { cuts[index].id = index + 1 }
        return Plan(duration: duration, cuts: cuts)
    }

    /// A word as it's compared: folded like the prompter folds it, numbers written out ("6" and
    /// "six", "1st" and "first" are the same word).
    static func canonical(_ raw: String) -> String {
        let word = PrompterScript.normalize(raw)
        return numberWords[word] ?? word
    }

    static func matches(_ heard: String, _ expected: String) -> Bool {
        !heard.isEmpty && PrompterScript.wordsMatch(heard, expected)
    }

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "ah", "hmm", "mm"]

    private static let numberWords: [String: String] = {
        let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
                    "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"]
        var map: [String: String] = [:]
        for (value, word) in ones.enumerated() { map[String(value)] = word }
        for (value, word) in [30: "thirty", 40: "forty", 50: "fifty", 60: "sixty", 70: "seventy", 80: "eighty",
                              90: "ninety", 100: "hundred"] {
            map[String(value)] = word
        }
        let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
        let suffixes = ["st", "nd", "rd", "th", "th", "th", "th", "th", "th", "th"]
        for index in ordinals.indices { map["\(index + 1)\(suffixes[index])"] = ordinals[index] }
        return map
    }()

    // MARK: Alignment

    struct Alignment {
        /// The script word each transcript word was read as, or nil (not in the script, or a filler).
        var matched: [Int?]
        /// The transcript word jumped somewhere else in the script (back for a retake, or ahead).
        var jumped: [Bool]
        /// The word took the place of a script word (read as part of the script, maybe misheard).
        var aligned: [Bool]
    }

    private enum Step: UInt8 { case start, insert, advance, jump }

    /// Lines the transcript up with the script, word by word, allowing the reader to go back
    /// (a retake), skip ahead, misread a word or say something that isn't in the script. The
    /// cheapest path wins (Viterbi over the script position).
    static func align(_ tokens: [String], filler: [Bool], to script: [String]) -> Alignment {
        let m = script.count
        let insertCost = 0.6, skipCost = 0.5, substituteCost = 1.2, jumpCost = 3.0, maxSkip = 3
        // cost[c]: the cheapest way to be at script position c (c words consumed so far).
        var cost = [Double](repeating: 1.0, count: m + 1)
        cost[0] = 0
        // Per spoken token: where each state came from, and how.
        var fromState: [[Int32]] = []
        var fromStep: [[Step]] = []
        var spokenIndex: [Int] = []
        for (index, token) in tokens.enumerated() where !filler[index] {
            spokenIndex.append(index)
            var next = [Double](repeating: .infinity, count: m + 1)
            var previous = [Int32](repeating: -1, count: m + 1)
            var step = [Step](repeating: .start, count: m + 1)
            var bestAll = 0
            for c in 1...m where cost[c] < cost[bestAll] { bestAll = c }
            for target in 0...m {
                // Said something that isn't the next word: the position stays.
                var best = cost[target] + insertCost, from = target, how = Step.insert
                if target > 0 {
                    let expected = script[target - 1]
                    let hit = matches(token, expected)
                    for skipped in 0...maxSkip {
                        let source = target - 1 - skipped
                        if source < 0 { break }
                        let value = cost[source] + Double(skipped) * skipCost + (hit ? 0 : substituteCost)
                        if value < best {
                            best = value
                            from = source
                            how = .advance
                        }
                    }
                    if hit, cost[bestAll] + jumpCost < best, abs(bestAll - (target - 1)) > maxSkip {
                        best = cost[bestAll] + jumpCost
                        from = bestAll
                        how = .jump
                    }
                }
                next[target] = best
                previous[target] = Int32(from)
                step[target] = how
            }
            cost = next
            fromState.append(previous)
            fromStep.append(step)
        }

        var matched = [Int?](repeating: nil, count: tokens.count)
        var jumped = [Bool](repeating: false, count: tokens.count)
        var aligned = [Bool](repeating: false, count: tokens.count)
        guard !spokenIndex.isEmpty else { return Alignment(matched: matched, jumped: jumped, aligned: aligned) }
        var state = cost.indices.min { cost[$0] < cost[$1] } ?? 0
        for row in stride(from: spokenIndex.count - 1, through: 0, by: -1) {
            let token = spokenIndex[row]
            let how = fromStep[row][state]
            if how == .advance || how == .jump, state > 0, matches(tokens[token], script[state - 1]) {
                matched[token] = state - 1
            }
            jumped[token] = how == .jump
            aligned[token] = how == .advance || how == .jump
            state = Int(fromState[row][state])
        }
        return Alignment(matched: matched, jumped: jumped, aligned: aligned)
    }

    // MARK: Retakes and false starts

    /// Earlier tries at a stretch of the script, all cut, before the read that's kept.
    struct Group {
        /// Transcript words cut, first to last.
        var first: Int
        var last: Int
        /// Reads of the line, the kept one included.
        var attempts: Int
        /// Every earlier try stopped well short of the end of its line.
        var allPartial: Bool
        var confidence: Double
    }

    /// The script's sentences, as ranges of spoken-word indices.
    static func sentenceRanges(_ script: PrompterScript) -> [ClosedRange<Int>] {
        var ends: [Int] = []
        for line in script.lines where !line.cue {
            for (position, word) in line.words.enumerated() {
                guard let index = word.spokenIndex else { continue }
                let text = word.runs.map(\.text).joined().trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)*_ "))
                // A sentence ends at . ! ? (or the Arabic question mark), and at the end of a line.
                if text.last.map({ ".!?؟…".contains($0) }) ?? false || position == line.words.count - 1 { ends.append(index) }
            }
        }
        var ranges: [ClosedRange<Int>] = []
        var start = 0
        for end in ends.sorted() where end >= start {
            ranges.append(start...end)
            start = end + 1
        }
        if start < script.spoken.count { ranges.append(start...(script.spoken.count - 1)) }
        return ranges
    }

    private static func findRetakes(_ alignment: Alignment, words: [Word], sentences: [ClosedRange<Int>],
                                    cut: inout [Bool], groups: inout [Group]) {
        let matched = alignment.matched
        var lastMatched: Int?
        for t in matched.indices {
            guard let target = matched[t] else { continue }
            defer { lastMatched = target }
            guard alignment.jumped[t], let previous = lastMatched, target <= previous else { continue }

            // The earlier try: back from here over words read at or past where the reader went
            // back to, words not in the script, and words already cut (a third try takes the
            // second and the first with it).
            var k = t - 1
            while k >= 0 {
                if cut[k] { k -= 1; continue }
                if let index = matched[k], index < target { break }
                k -= 1
            }
            let first = leadIn(from: k + 1, to: t, words: words, matched: matched, cut: cut)
            guard first < t else { continue }
            // Words after the try's last script word belong to it ("sorry, again") or to the
            // new read (its first word misheard): split at the longest pause between them.
            var end = t
            if let lastRead = (first..<t).last(where: { matched[$0] != nil && !cut[$0] }), lastRead + 1 < t {
                var split = t, longest = words[t].start - words[t - 1].end
                for index in (lastRead + 1)..<t {
                    let gap = words[index].start - words[index - 1].end
                    if gap > longest { longest = gap; split = index }
                }
                end = split
            }
            let earlier = Set((first..<end).filter { !cut[$0] }.compactMap { matched[$0] })
            guard !earlier.isEmpty else { continue }

            // The new read: on from here until the reader jumps again.
            var again = Set<Int>([target])
            var u = t + 1
            while u < matched.count, !alignment.jumped[u] {
                if let index = matched[u] { again.insert(index) }
                u += 1
            }
            // A phrase that merely comes up again isn't a retake: the new read has to cover
            // what the earlier try said.
            let covered = earlier.intersection(again).count
            guard again.count >= 3, covered >= max(2, Int((Double(earlier.count) * 0.5).rounded(.up))) else { continue }

            let sentence = sentences.first { $0.contains(target) } ?? target...target
            let reach = earlier.max() ?? target
            let partial = reach < sentence.upperBound && earlier.count <= 6
            let coverage = Double(covered) / Double(earlier.count)
            var confidence = coverage >= 0.8 ? 0.9 : 0.75
            let unmatched = (first..<end).filter { matched[$0] == nil && !cut[$0] }.count
            if unmatched > earlier.count { confidence -= 0.15 }
            addGroup(first: first, last: end - 1, partial: partial, confidence: confidence, cut: &cut, groups: &groups)
        }
    }

    /// Where a try starts: words before its first script word that aren't in the script stay
    /// when they lead in ("so", "and") or a pause sets them apart; otherwise they're part of it.
    private static func leadIn(from start: Int, to end: Int, words: [Word], matched: [Int?], cut: [Bool]) -> Int {
        var first = start
        while first < end, matched[first] == nil, !cut[first] { first += 1 }
        guard first < end, first > start else { return first }
        var lead = first
        while lead > start {
            let word = lead - 1
            let gap = words[lead].start - words[word].end
            if gap >= 0.4 || connectives.contains(canonical(words[word].text)) { break }
            lead = word
        }
        return lead
    }

    private static func addGroup(first: Int, last: Int, partial: Bool, confidence: Double,
                                 cut: inout [Bool], groups: inout [Group]) {
        guard first <= last else { return }
        if let index = groups.firstIndex(where: { $0.last + 1 >= first && $0.first <= last + 1 }) {
            groups[index].first = min(groups[index].first, first)
            groups[index].last = max(groups[index].last, last)
            groups[index].attempts += 1
            groups[index].allPartial = groups[index].allPartial && partial
            groups[index].confidence = min(groups[index].confidence, confidence)
        } else {
            groups.append(Group(first: first, last: last, attempts: 2, allPartial: partial, confidence: confidence))
        }
        for index in first...last { cut[index] = true }
    }

    /// Words the alignment couldn't place that end by saying again the script words just before
    /// where the read carries on ("put the light up, put the key light up high"): the
    /// first go at those words is the mistake, and the words said again are the read.
    private static func findRedos(_ alignment: inout Alignment, words: [Word], filler: [Bool], script: [String],
                                  sentences: [ClosedRange<Int>], cut: inout [Bool], groups: inout [Group]) {
        let matched = alignment.matched
        var t = 0
        while t < words.count {
            guard matched[t] == nil, !cut[t] else { t += 1; continue }
            var end = t
            while end + 1 < words.count, matched[end + 1] == nil, !cut[end + 1] { end += 1 }
            defer { t = end + 1 }
            guard end + 1 < words.count, let next = matched[end + 1], !cut[end + 1] else { continue }
            let run = (t...end).filter { !filler[$0] }
            guard run.count >= 2 else { continue }
            for length in stride(from: min(run.count, 12, next), through: 2, by: -1) {
                let suffix = Array(run.suffix(length))
                let tokens = suffix.map { canonical(words[$0].text) }
                guard matches(tokens[0], script[next - length]) else { continue }
                let hits = tokens.indices.filter { matches(tokens[$0], script[next - length + $0]) }.count
                guard hits >= 2, Double(hits) >= Double(length) * 0.6 else { continue }
                // The first go: back from the run over words read at or past where the redo starts.
                let target = next - length
                var k = t - 1
                while k >= 0 {
                    if cut[k] || matched[k] == nil { k -= 1; continue }
                    if let index = matched[k], index < target { break }
                    k -= 1
                }
                let first = leadIn(from: k + 1, to: t, words: words, matched: matched, cut: cut)
                let earlier = (first..<t).filter { !cut[$0] }.compactMap { matched[$0] }.filter { $0 >= target && $0 < next }
                // Only when the words said again are at least as close to the script as the
                // first go ("thanks for coming, thanks for being here" keeps both).
                guard Set(earlier).count <= hits, first < suffix[0] else { break }
                let sentence = sentences.first { $0.contains(target) } ?? target...target
                let partial = (earlier.max() ?? target) < sentence.upperBound && earlier.count <= 6
                addGroup(first: first, last: suffix[0] - 1, partial: partial,
                         confidence: hits == length ? 0.85 : 0.75, cut: &cut, groups: &groups)
                for index in suffix { alignment.aligned[index] = true }
                break
            }
        }
    }

    /// A few words that aren't placed in the script, then the line read from its start: the
    /// words were a first go at that line (too short a try for the alignment to call it a
    /// retake, so it took them as extra words).
    private static func findFalseStarts(_ alignment: Alignment, words: [Word], filler: [Bool], script: [String],
                                        sentences: [ClosedRange<Int>], cut: inout [Bool], groups: inout [Group]) {
        let matched = alignment.matched
        var t = 0
        while t < words.count {
            guard matched[t] == nil, !cut[t] else { t += 1; continue }
            var end = t
            while end + 1 < words.count, matched[end + 1] == nil, !cut[end + 1] { end += 1 }
            defer { t = end + 1 }
            guard end + 1 < words.count, let start = matched[end + 1], !cut[end + 1] else { continue }
            let tried = (t...end).filter { !filler[$0] }
            guard tried.count >= 2, tried.count <= 12 else { continue }
            // The try's words, in order, among the first words of the read that follows.
            var position = start, hits = 0, firstHit: Int?
            let limit = min(script.count, start + tried.count + 4)
            for index in tried {
                let token = canonical(words[index].text)
                if let found = (position..<max(position, limit)).first(where: { matches(token, script[$0]) }) {
                    hits += 1
                    if firstHit == nil { firstHit = found }
                    position = found + 1
                }
            }
            guard let firstHit, firstHit <= start + 1, hits >= 2, Double(hits) >= Double(tried.count) * 0.6 else { continue }
            let sentence = sentences.first { $0.contains(start) } ?? start...start
            let partial = position - 1 < sentence.upperBound
            addGroup(first: t, last: end, partial: partial, confidence: hits == tried.count ? 0.85 : 0.7,
                     cut: &cut, groups: &groups)
        }
    }

    private static func wordCut(for group: Group, words: [Word], cut: [Bool], duration: Double, settings: Settings) -> Cut {
        let kind: Kind = group.allPartial ? .falseStart : .retake
        let reason: String
        switch (kind, group.attempts) {
        case (.falseStart, 2): reason = "False start: kept the full read"
        case (.falseStart, _): reason = "\(group.attempts - 1) false starts: kept the full read"
        default: reason = "Repeated line: kept your \(ordinal(group.attempts)) read"
        }
        return makeCut(words: words, first: group.first, last: group.last, cut: cut, duration: duration,
                       kind: kind, reason: reason, confidence: group.confidence, settings: settings)
    }

    // MARK: Off-script asides

    /// Words that sound like talking to the crew or yourself, not to the audience.
    private static let asideCues: [[String]] = [
        ["redo"], ["again"], ["sorry"], ["hold", "on"], ["wait"], ["start", "over"], ["let", "me"], ["one", "more"],
        ["take"], ["mistake"], ["messed"], ["cut"], ["scratch", "that"], ["oops"],
    ]

    private static let connectives: Set<String> = ["so", "and", "but", "now", "then", "okay", "ok", "well", "right", "because", "or"]

    private static func offScriptCuts(_ alignment: Alignment, words: [Word], filler: [Bool], cut: inout [Bool],
                                      duration: Double, settings: Settings) -> [Cut] {
        var cuts: [Cut] = []
        var t = 0
        while t < words.count {
            func loose(_ index: Int) -> Bool { alignment.matched[index] == nil && !alignment.aligned[index] && !cut[index] }
            guard loose(t) else { t += 1; continue }
            var end = t
            while end + 1 < words.count, loose(end + 1) { end += 1 }
            defer { t = end + 1 }
            // Only between script reads: something read before and after.
            let before = (0..<t).last { !cut[$0] && alignment.matched[$0] != nil }
            let after = ((end + 1)..<words.count).first { !cut[$0] && alignment.matched[$0] != nil }
            guard before != nil, after != nil else { continue }
            // Connecting words at either end ("so", "and") stay with the script around them.
            var first = t, last = end
            while first <= last, connectives.contains(canonical(words[first].text)) || filler[first] { first += 1 }
            while last >= first, connectives.contains(canonical(words[last].text)) || filler[last] { last -= 1 }
            guard first <= last, words[last].end - words[first].start > settings.offScriptMinimum else { continue }

            let said = (first...last).map { canonical(words[$0].text) }
            let cue = asideCues.contains { phrase in
                said.indices.contains { start in
                    start + phrase.count <= said.count && phrase.indices.allSatisfy { said[start + $0] == phrase[$0] }
                }
            }
            let gapBefore = words[first].start - (first > 0 ? words[first - 1].end : 0)
            let gapAfter = (last + 1 < words.count ? words[last + 1].start : duration) - words[last].end
            // Without words like "sorry" or "again" it may well be an ad-lib: listed, but off.
            var confidence = cue ? 0.85 : 0.45
            if gapBefore >= 0.6 && gapAfter >= 0.6 { confidence += cue ? 0.1 : 0.05 }
            for index in first...last { cut[index] = true }
            cuts.append(makeCut(words: words, first: first, last: last, cut: cut, duration: duration, kind: .offScript,
                                reason: cue ? "Not in the script, sounds like an aside" : "Not in the script (an ad-lib? kept unless you tick it)",
                                confidence: min(confidence, 0.95), settings: settings))
        }
        return cuts
    }

    // MARK: Pauses

    private static func pauseCuts(words: [Word], cut: [Bool], settings: Settings) -> [Cut] {
        var cuts: [Cut] = []
        var previous: Int?
        for index in words.indices {
            if cut[index] {
                previous = nil  // a word cut sets its own spacing
                continue
            }
            defer { previous = index }
            guard let before = previous else { continue }
            let gap = words[index].start - words[before].end
            guard gap > settings.pauseLimit else { continue }
            let half = max(settings.padding, settings.pauseTarget / 2)
            let start = words[before].end + half
            let end = words[index].start - half
            cuts.append(Cut(id: 0, start: start, end: end, kind: .pause,
                            reason: "Pause of \(seconds(gap)) shortened to \(seconds(settings.pauseTarget))",
                            confidence: 0.9, removed: "", before: context(words, cut: cut, before: index - 1),
                            after: context(words, cut: cut, from: index), apply: true))
        }
        return cuts
    }

    // MARK: Cut boundaries

    /// The cut for words `first...last`: from just after the kept word before to just before the
    /// kept word after, leaving at most half the usual pause on each side, never inside a word.
    private static func makeCut(words: [Word], first: Int, last: Int, cut: [Bool], duration: Double, kind: Kind,
                                reason: String, confidence: Double, settings: Settings) -> Cut {
        let half = max(settings.padding, settings.pauseTarget / 2)
        let keptBefore = (0..<first).last { !cut[$0] }
        let keptAfter = ((last + 1)..<words.count).first { !cut[$0] }
        // Never into the words on either side, cut or not (a cut next to this one merges with it).
        let lower = first > 0 ? words[first - 1].end : 0
        let upper = last + 1 < words.count ? words[last + 1].start : duration
        let from = words[first].start, to = words[last].end
        // The silence on each side of the join: at most half the usual pause, so the words
        // either side end up about one pause apart.
        let start = lower + min(half, max(0, from - lower))
        let end = upper - min(half, max(0, upper - to))
        let removed = (first...last).map { words[$0].text }.joined(separator: " ")
        return Cut(id: 0, start: start, end: end, kind: kind, reason: reason, confidence: confidence, removed: removed,
                   before: keptBefore.map { context(words, cut: cut, before: $0) } ?? "",
                   after: keptAfter.map { context(words, cut: cut, from: $0) } ?? "",
                   apply: confidence >= settings.applyThreshold)
    }

    private static func context(_ words: [Word], cut: [Bool], before index: Int, count: Int = 5) -> String {
        guard index >= 0 else { return "" }
        let picked = (0...index).reversed().filter { !cut[$0] }.prefix(count).reversed()
        return picked.map { words[$0].text }.joined(separator: " ")
    }

    private static func context(_ words: [Word], cut: [Bool], from index: Int, count: Int = 5) -> String {
        guard index < words.count else { return "" }
        return (index..<words.count).filter { !cut[$0] }.prefix(count).map { words[$0].text }.joined(separator: " ")
    }

    /// Overlapping and touching cuts become one, as do cuts with no word between them (only
    /// cuts that are both on, or both off).
    static func merge(_ cuts: [Cut], words: [Word] = [], touching: Double = 0.05) -> [Cut] {
        var merged: [Cut] = []
        for cut in cuts.sorted(by: { $0.start < $1.start }) {
            if var last = merged.last, cut.apply == last.apply,
               cut.start - last.end <= touching
                || (!words.isEmpty && !words.contains { ($0.start + $0.end) / 2 > last.end && ($0.start + $0.end) / 2 < cut.start }) {
                let longer = cut.duration > last.duration ? cut : last
                last.kind = longer.kind
                if !last.reason.contains(cut.reason) { last.reason += "; " + cut.reason }
                last.removed = [last.removed, cut.removed].filter { !$0.isEmpty }.joined(separator: " ")
                last.after = cut.after
                last.end = max(last.end, cut.end)
                last.confidence = min(last.confidence, cut.confidence)
                merged[merged.count - 1] = last
            } else {
                merged.append(cut)
            }
        }
        return merged
    }

    // MARK: Sound

    /// How loud the take is every 10 ms, to keep cuts in the quiet.
    struct Levels {
        static let hop = 0.01
        /// dB, scaled like 16-bit samples (as Finishing measures).
        let db: [Double]
        /// Quieter than this is silence: the take's 10th percentile plus 10 dB.
        let threshold: Double

        init(db: [Double]) {
            self.db = db
            let sorted = db.sorted()
            threshold = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.1)] + 10
        }

        init(samples: [Float], sampleRate: Double) {
            let window = max(1, Int(Self.hop * sampleRate))
            var db: [Double] = []
            db.reserveCapacity(samples.count / window + 1)
            var start = 0
            while start < samples.count {
                let end = min(samples.count, start + window)
                var sum: Float = 0
                for i in start..<end { sum += samples[i] * samples[i] }
                db.append(20 * log10(Double((sum / Float(end - start)).squareRoot()) * 32_768 + 1))
                start = end
            }
            self.init(db: db)
        }

        func isQuiet(at time: Double) -> Bool {
            let index = Int(time / Self.hop)
            guard index >= 0, index < db.count else { return true }
            return db[index] < threshold
        }

        /// Quiet for the next (or, backwards, the last) 30 ms from `time`.
        private func quietStretch(at time: Double, backwards: Bool) -> Bool {
            (0..<3).allSatisfy { isQuiet(at: time + (backwards ? -1 : 1) * Double($0) * Self.hop) }
        }

        /// Moves a cut's edges into silence: the start later, past a word's tail, and the end
        /// earlier, before the next word's first sound. A pause cut where it isn't quiet (a word
        /// the transcript missed) is dropped.
        func refine(_ cut: Cut, words: [Word]) -> Cut? {
            var cut = cut
            if cut.kind == .pause {
                let steps = max(1, Int((cut.end - cut.start) / Self.hop))
                let quiet = (0..<steps).filter { isQuiet(at: cut.start + Double($0) * Self.hop) }.count
                if Double(quiet) / Double(steps) < 0.8 { return nil }
            }
            // Not into the words that stay, and not past the words that go.
            let nextWord = words.first { $0.start >= cut.start - 0.001 }?.start ?? cut.end
            let lastWord = words.last { $0.end <= cut.end + 0.001 }?.end ?? cut.start
            let latestStart = min(cut.end, max(cut.start, nextWord), cut.start + 0.6)
            if !quietStretch(at: cut.start, backwards: false) {
                var time = cut.start
                while time < latestStart, !quietStretch(at: time, backwards: false) { time += Self.hop }
                if time < latestStart { cut.start = time + Self.hop }
            }
            let earliestEnd = max(cut.start, min(cut.end, lastWord), cut.end - 0.6)
            if !quietStretch(at: cut.end, backwards: true) {
                var time = cut.end
                while time > earliestEnd, !quietStretch(at: time, backwards: true) { time -= Self.hop }
                if time > earliestEnd { cut.end = time - Self.hop }
            }
            return cut.end > cut.start ? cut : nil
        }
    }

    // MARK: Segment math

    /// What's left of 0...duration after the cuts, in order. Slivers under 50 ms go too.
    static func keptSegments(cutting cuts: [ClosedRange<Double>], duration: Double, minimum: Double = 0.05) -> [ClosedRange<Double>] {
        var segments: [ClosedRange<Double>] = []
        var cursor = 0.0
        for cut in cuts.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let start = max(0, cut.lowerBound), end = min(duration, cut.upperBound)
            if start - cursor >= minimum { segments.append(cursor...start) }
            cursor = max(cursor, end)
        }
        if duration - cursor >= minimum { segments.append(cursor...duration) }
        return segments
    }

    static func length(of segments: [ClosedRange<Double>]) -> Double {
        segments.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    /// Where a moment of the cleaned take (`time` seconds in) is in the original take.
    static func takeTime(_ time: Double, kept: [ClosedRange<Double>]) -> Double {
        var elapsed = 0.0
        for segment in kept {
            let length = segment.upperBound - segment.lowerBound
            if time <= elapsed + length { return segment.lowerBound + max(0, time - elapsed) }
            elapsed += length
        }
        return kept.last?.upperBound ?? time
    }

    /// Where a moment of the original take lands in the cleaned take, or nil if it's cut.
    static func cleanedTime(_ time: Double, kept: [ClosedRange<Double>]) -> Double? {
        var elapsed = 0.0
        for segment in kept {
            if segment.contains(time) { return elapsed + time - segment.lowerBound }
            elapsed += segment.upperBound - segment.lowerBound
        }
        return nil
    }

    /// The pieces of the original take that make up `range` of the cleaned take, and where each
    /// goes (cleaned time, from the start of `range`).
    static func pieces(of range: ClosedRange<Double>, kept: [ClosedRange<Double>]) -> [(source: ClosedRange<Double>, at: Double)] {
        var result: [(source: ClosedRange<Double>, at: Double)] = []
        var elapsed = 0.0
        for segment in kept {
            let length = segment.upperBound - segment.lowerBound
            let from = max(range.lowerBound, elapsed), to = min(range.upperBound, elapsed + length)
            if to > from {
                let source = (segment.lowerBound + from - elapsed)...(segment.lowerBound + to - elapsed)
                result.append((source, from - range.lowerBound))
            }
            elapsed += length
        }
        return result
    }

    /// The kept parts of `samples` end to end, with a short crossfade at each join so there's no
    /// click. Each join fades across the cut's edges (centred on it), so the result is exactly
    /// as long as the kept parts and the sound stays in step with the picture.
    static func splice(_ samples: [Float], kept: [ClosedRange<Double>], sampleRate: Double, crossfade: Double = 0.03) -> [Float] {
        let ranges = kept.map { segment -> Range<Int> in
            let from = min(samples.count, max(0, Int((segment.lowerBound * sampleRate).rounded())))
            let to = min(samples.count, max(from, Int((segment.upperBound * sampleRate).rounded())))
            return from..<to
        }
        var output: [Float] = []
        output.reserveCapacity(ranges.reduce(0) { $0 + $1.count })
        let half = Int(crossfade * sampleRate / 2)
        for (index, range) in ranges.enumerated() {
            if index == 0 || half == 0 || output.isEmpty {
                output += samples[range]
                continue
            }
            // Fade across the join: the end of the last part out, the start of this one in.
            let previous = ranges[index - 1]
            let join = output.count
            let fade = min(half, join, range.count / 2, previous.count / 2)
            for i in -fade..<fade {
                let gain = Float(i + fade) / Float(2 * fade)
                let outgoing = previous.upperBound + i, incoming = range.lowerBound + i
                let a = outgoing >= 0 && outgoing < samples.count ? samples[outgoing] : 0
                let b = incoming >= 0 && incoming < samples.count ? samples[incoming] : 0
                let mixed = a * (1 - gain) + b * gain
                if i < 0 { output[join + i] = mixed } else { output.append(mixed) }
            }
            output += samples[(range.lowerBound + fade)..<range.upperBound]
        }
        return output
    }

    // MARK: Words

    static func seconds(_ value: Double) -> String {
        value >= 10 ? "\(Int(value.rounded())) s" : String(format: "%.1f s", value)
    }

    static func ordinal(_ number: Int) -> String {
        let words = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
        return number >= 1 && number <= words.count ? words[number - 1] : "last"
    }

    /// "1:05" for a time in the take.
    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
