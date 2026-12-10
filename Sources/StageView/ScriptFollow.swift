import Foundation

/// A script as the prompter shows it, and the words a host reads aloud, for voice following.
/// Ported from PodGlue's teleprompter (apps/main/src/lib/teleprompter/followSpeech.ts) so the
/// two follow a reader the same way. Markdown headings are cues: shown, never read aloud.
struct PrompterScript {
    struct Run: Hashable {
        let text: String
        let bold: Bool
        let italic: Bool
    }

    struct Word: Hashable {
        let runs: [Run]
        /// Index into `spoken`, or nil for words on a cue line.
        let spokenIndex: Int?
    }

    struct Line: Identifiable {
        let id: Int
        let cue: Bool
        /// A blank line came before this one in the file.
        let startsParagraph: Bool
        let words: [Word]
        /// Arabic, Hebrew and other right-to-left lines run from the right edge.
        let rightToLeft: Bool
    }

    let title: String
    let lines: [Line]
    /// Normalized words a host reads aloud, in order.
    let spoken: [String]
    /// Where each spoken word sits: its line, and its position in that line.
    let locations: [(line: Int, word: Int)]
    /// Most of what's read is right to left (an Arabic script, say).
    let rightToLeft: Bool
    /// "ar" for a mostly Arabic script, so voice following listens in Arabic.
    let languageCode: String?

    static let wordsPerMinute = 150.0

    func minutes(from cursor: Int = 0, speed: Double = 1) -> Int {
        Int((Double(max(spoken.count - cursor, 0)) / (Self.wordsPerMinute * speed)).rounded(.up))
    }

    init(markdown text: String, fallbackTitle: String) {
        var lines: [Line] = []
        var spoken: [String] = []
        var locations: [(line: Int, word: Int)] = []
        var title: String?
        var blankBefore = false

        for raw in Self.bodyLines(text) {
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                blankBefore = true
                continue
            }
            if Self.isRule(raw) { continue }
            // Headings and "> notes" are cues: shown on the prompter, never read aloud.
            let note = raw.range(of: #"^\s{0,3}>\s?"#, options: .regularExpression)
            let cue = Self.isHeading(raw) || note != nil
            var source = Self.isHeading(raw) ? Self.stripHeading(raw) : note.map { String(raw[$0.upperBound...]) } ?? raw
            source = Self.stripListMarker(source)
            let words = Self.words(in: Self.runs(fromMarkdownLine: source))
            guard !words.isEmpty else { continue }
            if Self.isHeading(raw), title == nil { title = words.map { $0.map(\.text).joined() }.joined(separator: " ") }

            let lineIndex = lines.count
            let built: [Word] = words.enumerated().map { index, runs in
                guard !cue else { return Word(runs: runs, spokenIndex: nil) }
                spoken.append(Self.normalize(runs.map(\.text).joined()))
                locations.append((lineIndex, index))
                return Word(runs: runs, spokenIndex: spoken.count - 1)
            }
            lines.append(Line(id: lineIndex, cue: cue, startsParagraph: blankBefore && lineIndex > 0, words: built,
                              rightToLeft: Self.isRightToLeft(source)))
            blankBefore = false
        }
        self.title = title ?? fallbackTitle
        self.lines = lines
        self.spoken = spoken
        self.locations = locations
        let rtlWords = spoken.filter { Self.isRightToLeft($0) }.count
        self.rightToLeft = rtlWords * 2 > spoken.count
        let arabic = spoken.filter { $0.unicodeScalars.contains(where: Self.isArabic) }.count
        self.languageCode = arabic * 2 > spoken.count ? "ar" : nil
    }

    // MARK: Markdown

    /// The file's lines without YAML front matter.
    private static func bodyLines(_ text: String) -> [String] {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            lines.removeSubrange(0...end)
        }
        return lines
    }

    private static func isRule(_ line: String) -> Bool {
        line.range(of: #"^\s*([-*_])(\s*\1){2,}\s*$"#, options: .regularExpression) != nil
    }

    private static func isHeading(_ line: String) -> Bool {
        line.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) != nil
    }

    private static func stripHeading(_ line: String) -> String {
        line.replacingOccurrences(of: #"^\s{0,3}#{1,6}\s+"#, with: "", options: .regularExpression)
    }

    private static func stripListMarker(_ line: String) -> String {
        line.replacingOccurrences(of: #"^\s*([-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression)
    }

    /// Bold and italic runs of one line, markers removed. Anything markdown can't parse stays as written.
    private static func runs(fromMarkdownLine line: String) -> [Run] {
        guard let parsed = try? AttributedString(
            markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return [Run(text: line, bold: false, italic: false)]
        }
        return parsed.runs.map { run in
            let intent = run.inlinePresentationIntent ?? []
            return Run(text: String(parsed[run.range].characters),
                       bold: intent.contains(.stronglyEmphasized),
                       italic: intent.contains(.emphasized))
        }
    }

    /// Splits runs into words at whitespace. A token with nothing to say (a dash, an emoji)
    /// rides with its neighbour, so every shown word can be pointed at.
    private static func words(in runs: [Run]) -> [[Run]] {
        var tokens: [[Run]] = []
        var current: [Run] = []
        func flush() {
            if !current.isEmpty { tokens.append(current) }
            current = []
        }
        for run in runs {
            var piece = ""
            for character in run.text {
                if character.isWhitespace {
                    if !piece.isEmpty { current.append(Run(text: piece, bold: run.bold, italic: run.italic)) }
                    piece = ""
                    flush()
                } else {
                    piece.append(character)
                }
            }
            if !piece.isEmpty { current.append(Run(text: piece, bold: run.bold, italic: run.italic)) }
        }
        flush()

        var words: [[Run]] = []
        var pending: [Run] = []
        let space = Run(text: " ", bold: false, italic: false)
        for token in tokens {
            if !normalize(token.map(\.text).joined()).isEmpty {
                words.append(pending.isEmpty ? token : pending + [space] + token)
                pending = []
            } else if !words.isEmpty {
                words[words.count - 1] += [space] + token
            } else {
                pending += pending.isEmpty ? token : [space] + token
            }
        }
        if !pending.isEmpty { words.append(pending) }
        return words
    }

    // MARK: Following

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "ah", "hmm", "mm"]

    /// Folds a word for matching: case, diacritics, harakat and apostrophes go; letters of every script stay.
    /// The direction of a piece of text, from its first letter that has one (as the Unicode
    /// bidi rules do): Arabic or Hebrew first means right to left.
    static func isRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
            default: return false
            }
        }
        return false
    }

    static func isArabic(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return true
        default: return false
        }
    }

    static func normalize(_ raw: String) -> String {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var result = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                if !"ʿʾ".unicodeScalars.contains(scalar) { result.append(scalar) }
            default:
                break
            }
        }
        // Arabic is written several ways for the same word; speech recognition and scripts don't
        // always agree on hamza seats, tā' marbūṭa or alif maqṣūra, so they count as the same.
        return String(result).lowercased()
            .replacingOccurrences(of: "[أإآٱ]", with: "ا", options: .regularExpression)
            .replacingOccurrences(of: "ة", with: "ه")
            .replacingOccurrences(of: "ى", with: "ي")
            .replacingOccurrences(of: "ـ", with: "")
    }

    static func spokenWords(_ heard: String) -> [String] {
        heard.split(whereSeparator: \.isWhitespace).map { normalize(String($0)) }
            .filter { !$0.isEmpty && !fillers.contains($0) }
    }

    /// Speech recognition drops endings and swaps near-homophones; be forgiving, but not on short words.
    static func wordsMatch(_ spoken: String, _ expected: String) -> Bool {
        if spoken == expected { return true }
        guard spoken.count >= 5, expected.count >= 5 else { return false }
        return editDistanceAtMostOne(Array(spoken), Array(expected))
    }

    private static func editDistanceAtMostOne(_ a: [Character], _ b: [Character]) -> Bool {
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                i += 1
                j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if a.count > b.count { i += 1 } else if b.count > a.count { j += 1 } else { i += 1; j += 1 }
        }
        return edits + (a.count - i) + (b.count - j) <= 1
    }

    private static func isLatinOrDigit(_ word: String) -> Bool {
        word.unicodeScalars.contains { ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// Unread words that can be passed over without a long run of evidence (a dropped or misheard word).
    static let skipSlack = 2
    /// Words in a row needed to jump ahead past unread text.
    static let skipRun = 5

    /// Whether `phrase` appears, word for word, in `text`.
    private static func saidBefore(_ phrase: [String], in text: ArraySlice<String>) -> Bool {
        guard !phrase.isEmpty, text.count >= phrase.count else { return false }
        let text = Array(text)
        return (0...(text.count - phrase.count)).contains { start in
            phrase.indices.allSatisfy { wordsMatch(phrase[$0], text[start + $0]) }
        }
    }

    /// Where the cursor should be after hearing `heard`. Unchanged when nothing just ahead lines up
    /// (ad-libs, silence, a misheard phrase), and never moves backwards.
    func advance(from cursor: Int, heard: String, lookahead: Int = 40, window: Int = 6) -> (cursor: Int, matched: Bool) {
        let tail = Array(Self.spokenWords(heard).suffix(window))
        guard tail.count >= 2, !spoken.isEmpty else { return (cursor, false) }
        let needed = min(tail.count, max(3, Int((Double(tail.count) * 0.67).rounded(.up))))

        // An English recogniser never produces Arabic (or other scripts), so those words are stepped over.
        let hearsOtherScripts = tail.contains { !Self.isLatinOrDigit($0) }
        let positions = spoken.indices.filter { hearsOtherScripts || Self.isLatinOrDigit(spoken[$0]) }
        let words = positions.map { spoken[$0] }
        guard let first = positions.firstIndex(where: { $0 >= cursor }) else { return (cursor, false) }

        // Nothing new said: the heard words are the ones just read, sent again (the recognizer
        // repeats itself during pauses and when it revises a phrase). Matching them further on
        // would jump to wherever the same phrase comes up again. Unless what lines up ahead is
        // clearly better evidence than the echo: a new sentence that resembles the one just read
        // (one word different) matches the unread text exactly, which beats matching the old text.
        var behind = 0
        var stale = false
        if first > 0 {
            let compared = min(tail.count, first)
            for back in 0..<compared where Self.wordsMatch(tail[tail.count - 1 - back], words[first - 1 - back]) {
                behind += 1
            }
            stale = behind >= compared - 1 && behind >= 2
        }

        var bestEnd = -1
        var bestScore = 0
        let lastEnd = min(words.count, first + lookahead)
        if first + 1 <= lastEnd {
            for end in (first + 1)...lastEnd {
                guard Self.wordsMatch(tail[tail.count - 1], words[end - 1]) else { continue }
                var score = 0, run = 0, unbroken = true, earliest = end - 1
                for back in 0..<tail.count {
                    let index = end - 1 - back
                    if index < 0 { break }
                    if Self.wordsMatch(tail[tail.count - 1 - back], words[index]) {
                        score += 1
                        earliest = index
                        if unbroken { run += 1 }
                    } else {
                        unbroken = false
                    }
                }
                // A skipped phrase breaks the window, so a clean run of the latest words also counts.
                var quality = run >= 3 || score >= needed ? max(run, score) : 0
                // Reading on from the cursor, the heard words line up with the words just read. A
                // match that only starts further ahead means jumping over unread text, which is
                // usually a phrase that comes up again later in the script. Only a long unbroken
                // run (someone really skipped ahead) moves the prompter there.
                if earliest - first > Self.skipSlack {
                    // Words that were also in what's been read already are you saying them
                    // again, not skipping ahead to where they come up next.
                    if run < Self.skipRun || Self.saidBefore(Array(tail.suffix(run)), in: words[max(0, first - 80)..<first]) {
                        quality = 0
                    }
                }
                // Nearest to the cursor wins a tie, so a repeated phrase doesn't jump ahead.
                if quality > bestScore {
                    bestScore = quality
                    bestEnd = end
                }
            }
        }
        guard bestEnd >= 0, !(stale && bestScore <= behind) else { return (cursor, false) }
        return (positions[bestEnd - 1] + 1, true)
    }
}

extension PrompterScript {
    /// The first spoken word of the line `cursor` is on, so a continued take starts the line
    /// again. The end of the script stays the end.
    func lineStart(for cursor: Int) -> Int {
        guard cursor < spoken.count else { return spoken.count }
        let line = locations[max(cursor, 0)].line
        var start = max(cursor, 0)
        while start > 0, locations[start - 1].line == line { start -= 1 }
        return start
    }
}
