import Foundation

/// Finds a script, background or episode by what a person (or an agent) calls it: its id, its
/// name, part of its name, or its name with a typo. Several equally good matches are reported
/// as ambiguous rather than guessed.
public enum FuzzyMatch {
    public struct Candidate: Equatable, Sendable {
        public let id: String
        public let name: String
        /// Other names it goes by (a file name, a heading).
        public let aliases: [String]

        public init(id: String, name: String, aliases: [String] = []) {
            self.id = id
            self.name = name
            self.aliases = aliases
        }

        var names: [String] { [name] + aliases }
    }

    public enum Result: Equatable, Sendable {
        case found(Candidate)
        case ambiguous([Candidate])
        case none(suggestions: [Candidate])
    }

    public static func find(_ query: String, in candidates: [Candidate]) -> Result {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none(suggestions: Array(candidates.prefix(5))) }
        if let exact = candidates.first(where: { $0.id == trimmed }) { return .found(exact) }

        let wanted = key(trimmed)
        let words = tokens(trimmed)
        // Tiers, best first: the same name; a name starting with the query; every word of the
        // query in the name; most words in the name, allowing a typo each.
        let tiers: [(Candidate) -> Bool] = [
            { $0.names.contains { key($0) == wanted } },
            { $0.names.contains { key($0).hasPrefix(wanted) } },
            { candidate in candidate.names.contains { name in key(name).contains(wanted) } },
            { candidate in candidate.names.contains { name in
                let have = tokens(name)
                return !words.isEmpty && words.allSatisfy { word in have.contains { $0.hasPrefix(word) } }
            } },
        ]
        for tier in tiers {
            let matches = candidates.filter(tier)
            if matches.count == 1 { return .found(matches[0]) }
            if matches.count > 1 { return .ambiguous(matches) }
        }

        let scored = candidates.map { ($0, score(words, $0)) }.filter { $0.1 > 0 }
        guard let best = scored.map(\.1).max() else { return .none(suggestions: Array(candidates.prefix(5))) }
        let top = scored.filter { $0.1 == best }.map(\.0)
        if best >= 0.5 {
            return top.count == 1 ? .found(top[0]) : .ambiguous(top)
        }
        return .none(suggestions: Array(scored.sorted { $0.1 > $1.1 }.map(\.0).prefix(5)))
    }

    /// Lowercase letters and digits only: "Warm-Studio 2" and "warm studio 2" are the same.
    static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }

    /// The share of the query's words found in the candidate's names, a typo allowed in longer words.
    static func score(_ words: [String], _ candidate: Candidate) -> Double {
        guard !words.isEmpty else { return 0 }
        let have = candidate.names.flatMap(tokens)
        let found = words.filter { word in
            have.contains { $0 == word || (word.count >= 4 && closeEnough(word, $0)) }
        }
        return Double(found.count) / Double(words.count)
    }

    /// One letter added, dropped, changed, or two swapped.
    static func closeEnough(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1 else { return false }
        // Levenshtein with transpositions, stopped early past 1.
        var previous2 = [Int](), previous = Array(0...y.count)
        for i in 1...max(x.count, 1) where !x.isEmpty {
            var current = [i] + [Int](repeating: 0, count: y.count)
            for j in stride(from: 1, through: y.count, by: 1) {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, x[i - 1] == y[j - 2], x[i - 2] == y[j - 1] {
                    current[j] = min(current[j], previous2[j - 2] + 1)
                }
            }
            previous2 = previous
            previous = current
        }
        return previous[y.count] <= 1
    }
}
