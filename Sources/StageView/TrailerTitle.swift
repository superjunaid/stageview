import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Something that suggests a trailer's title from the words in it. Returns nil when it can't
/// (not available, the language isn't one it has); throwing counts the same (it refused).
protocol TrailerTitleProvider: Sendable {
    func title(for text: String, language: String?) async throws -> String?
}

/// The trailer's title: Apple's on-device model suggests one from the chosen bites' words, when
/// this Mac has it (macOS 26 or later, Apple Intelligence on) and it has the language. Otherwise,
/// or when it refuses, is slow or answers with something that isn't a title, the script or take's
/// own title. Never waits more than a few seconds.
enum TrailerTitle {
    struct Result: Equatable {
        let title: String
        let fromModel: Bool
    }

    static let timeout = 5.0
    static let maximumLength = 60

    static func make(for bites: [Trailer.Bite], fallback: String, provider: TrailerTitleProvider?,
                     timeout: Double = TrailerTitle.timeout) async -> Result {
        let fallbackResult = Result(title: fallback, fromModel: false)
        guard let provider, !bites.isEmpty else { return fallbackResult }
        let text = bites.map(\.text).joined(separator: "\n")
        let language = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        let answer = await firstOf(timeout: timeout) {
            try? await provider.title(for: text, language: language)
        }
        guard let answer, let title = clean(answer) else { return fallbackResult }
        return Result(title: title, fromModel: true)
    }

    /// The provider's answer, or nil after `timeout` seconds; a slow provider is left to finish
    /// on its own and its answer ignored.
    private static func firstOf(timeout: Double, _ work: @escaping @Sendable () async -> String?) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let once = Once(continuation)
            let worker = Task.detached(priority: .utility) {
                once.resume(await work())
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                worker.cancel()
                once.resume(nil)
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }
        func resume(_ value: String?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }

    /// A model's answer as a title: the first line, without quotes, a "Title:" label or a final
    /// full stop, and no longer than 60 characters. Nil for an empty answer or a refusal.
    static func clean(_ raw: String) -> String? {
        var line = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        if let colon = line.range(of: "title:", options: [.caseInsensitive, .anchored]) { line = String(line[colon.upperBound...]) }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’*#` ").union(.whitespaces))
        while let last = line.last, ".".contains(last) { line.removeLast() }
        line = line.trimmingCharacters(in: .whitespaces)
        let lower = line.lowercased()
        let refusals = ["i'm sorry", "i’m sorry", "sorry", "i can't", "i can’t", "i cannot", "as an ai", "i am unable", "i'm unable", "unable to"]
        guard !line.isEmpty, !refusals.contains(where: { lower.hasPrefix($0) }) else { return nil }
        if line.count > maximumLength {
            let cut = line.prefix(maximumLength)
            line = String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]).trimmingCharacters(in: .whitespaces)
        }
        return line.isEmpty ? nil : line
    }

    /// Apple's on-device model, when this Mac has one.
    static var onDevice: TrailerTitleProvider? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) { return OnDeviceTitleProvider() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
/// Asks Apple's on-device model (Foundation Models) for a title. Nothing leaves the Mac.
@available(macOS 26, *)
struct OnDeviceTitleProvider: TrailerTitleProvider {
    func title(for text: String, language: String?) async throws -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }
        if let language, !model.supportsLocale(Locale(identifier: language)) { return nil }
        let session = LanguageModelSession(
            instructions: "You write titles for short video trailers. Answer with one title of two to six words, in the same "
                + "language as the lines you're given, with no quotes and nothing else.")
        let response = try await session.respond(to: "Lines from the trailer:\n\(text)\n\nTitle:",
                                                 options: GenerationOptions(temperature: 0.2, maximumResponseTokens: 40))
        return response.content
    }
}
#endif
