import AVFoundation
import Speech

/// After-recording processing: pulls the audio out of a recording (kept as .m4a for podcast
/// editing if asked) and transcribes it on this Mac, writing .txt and .srt next to the video.
enum Transcription {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Word {
        let start: Double
        let end: Double
        let text: String
    }

    struct Segment {
        let start: Double
        let end: Double
        let text: String
        /// Word timings, for captions that follow the speech word by word.
        var words: [Word] = []
    }

    /// Returns the transcript (.txt) when transcribing.
    static func process(movie: URL, keepAudio: Bool, transcribe: Bool) async throws -> URL? {
        let base = movie.deletingPathExtension()
        let audioURL = keepAudio
            ? base.appendingPathExtension("m4a")
            : FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        defer { if !keepAudio { try? FileManager.default.removeItem(at: audioURL) } }
        try await exportAudio(from: movie, to: audioURL)

        guard transcribe else { return nil }
        guard #available(macOS 26, *) else { throw Failure("Transcription needs macOS 26 or later.") }
        let segments = try await recognize(audioURL)
        guard !segments.isEmpty else { throw Failure("No speech was found in the recording.") }

        let textURL = base.appendingPathExtension("txt")
        try plainText(segments).write(to: textURL, atomically: true, encoding: .utf8)
        try subtitles(segments).write(to: base.appendingPathExtension("srt"), atomically: true, encoding: .utf8)
        return textURL
    }

    /// What was said in an audio file and when. `language` ("ar") is the script's, when it isn't
    /// the Mac's own; nil listens in the Mac's language.
    static func segments(ofAudio audioURL: URL, language: String? = nil) async throws -> [Segment] {
        guard #available(macOS 26, *) else { throw Failure("Transcription needs macOS 26 or later.") }
        return try await recognize(audioURL, language: language)
    }

    /// What was said in a recording and when, from its audio.
    static func segments(of movie: URL, language: String? = nil) async throws -> [Segment] {
        guard #available(macOS 26, *) else { throw Failure("Transcription needs macOS 26 or later.") }
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        try await exportAudio(from: movie, to: audioURL)
        return try await recognize(audioURL, language: language)
    }

    private static func exportAudio(from movie: URL, to audioURL: URL) async throws {
        try? FileManager.default.removeItem(at: audioURL)
        let asset = AVURLAsset(url: movie)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure("Couldn't read the recording's audio.")
        }
        if #available(macOS 15, *) {
            try await session.export(to: audioURL, as: .m4a)
        } else {
            session.outputURL = audioURL
            session.outputFileType = .m4a
            await session.export()
            if let error = session.error { throw error }
        }
    }

    @available(macOS 26, *)
    private static func recognize(_ audioURL: URL, language: String? = nil) async throws -> [Segment] {
        // Like voice following: the transcription model for English and most languages, and the
        // dictation model for a script in a language it doesn't have (Arabic).
        let module: any SpeechModule
        let collector: Task<[Segment], Error>
        if let language, await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) == nil {
            guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
                throw Failure("This Mac's speech recognition doesn't have the script's language.")
            }
            let dictation = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
                                                 reportingOptions: [], attributeOptions: [.audioTimeRange])
            module = dictation
            collector = Task {
                var segments: [Segment] = []
                for try await result in dictation.results {
                    if let segment = segment(result.text, range: result.range) { segments.append(segment) }
                }
                return segments
            }
        } else {
            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.map { Locale(identifier: $0) } ?? .current)
                ?? Locale(identifier: "en-US")
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                                attributeOptions: [.audioTimeRange])
            module = transcriber
            collector = Task {
                var segments: [Segment] = []
                for try await result in transcriber.results {
                    if let segment = segment(result.text, range: result.range) { segments.append(segment) }
                }
                return segments
            }
        }
        // The speech model downloads once (it's shared with other apps), then works offline.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let file = try AVAudioFile(forReading: audioURL)
        if let end = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collector.value
    }

    /// One recognized phrase, with its words' timings.
    @available(macOS 26, *)
    private static func segment(_ attributed: AttributedString, range: CMTimeRange) -> Segment? {
        let text = String(attributed.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var words: [Word] = []
        for run in attributed.runs {
            guard let timeRange = run.audioTimeRange else { continue }
            let token = String(attributed[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            // Punctuation on its own rides with the word before it.
            if let last = words.last, PrompterScript.normalize(token).isEmpty {
                words[words.count - 1] = Word(start: last.start, end: max(last.end, timeRange.end.seconds), text: last.text + token)
            } else {
                words.append(Word(start: timeRange.start.seconds, end: timeRange.end.seconds, text: token))
            }
        }
        return Segment(start: range.start.seconds, end: range.end.seconds, text: text, words: words)
    }

    /// Paragraphs break where the speaker pauses.
    static func plainText(_ segments: [Segment]) -> String {
        var text = ""
        for (index, segment) in segments.enumerated() {
            if index > 0 { text += segment.start - segments[index - 1].end > 1.5 ? "\n\n" : " " }
            text += segment.text
        }
        return text + "\n"
    }

    static func subtitles(_ segments: [Segment]) -> String {
        func timestamp(_ seconds: Double) -> String {
            let milliseconds = Int((max(seconds, 0) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60,
                          milliseconds / 1000 % 60, milliseconds % 1000)
        }
        return segments.enumerated().map { index, segment in
            "\(index + 1)\n\(timestamp(segment.start)) --> \(timestamp(segment.end))\n\(segment.text)\n"
        }.joined(separator: "\n")
    }
}
