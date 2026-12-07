import AVFoundation

/// Pauses in a recording, in the camera's own clock. Every file of a recording (program, clean,
/// ISO camera, ISO audio) shares one timeline, so each gets the same offset and they stay in
/// sync. Media inside a pause is left out; media after it is moved earlier by the time paused so
/// far, which makes the file one continuous take with no gap.
struct PauseTimeline: Equatable {
    struct Gap: Equatable {
        let start: CMTime
        let end: CMTime
        var duration: CMTime { end - start }
    }

    /// A part of a buffer's time range that's kept, and how much earlier it goes in the file.
    struct Piece: Equatable {
        let start: CMTime
        let end: CMTime
        let offset: CMTime
    }

    private(set) var gaps: [Gap] = []
    /// Where the current pause started, while paused.
    private(set) var pausedAt: CMTime?

    var isPaused: Bool { pausedAt != nil }

    /// Everything paused so far (closed pauses only).
    var totalPaused: CMTime { gaps.reduce(.zero) { $0 + $1.duration } }

    /// Starts a pause at `time`: nothing from `time` on is kept until `resume(at:)`.
    mutating func pause(at time: CMTime) {
        guard pausedAt == nil, time.isNumeric else { return }
        // A pause can't start inside an earlier one.
        pausedAt = max(time, gaps.last?.end ?? time)
    }

    /// Ends the pause: media from `time` on is kept again.
    mutating func resume(at time: CMTime) {
        guard let start = pausedAt, time.isNumeric else { return }
        gaps.append(Gap(start: start, end: max(time, start)))
        pausedAt = nil
    }

    /// How much earlier media at `time` goes in the file, or nil when `time` is inside a pause.
    func offset(at time: CMTime) -> CMTime? {
        if let pausedAt, time >= pausedAt { return nil }
        var offset = CMTime.zero
        for gap in gaps {
            if time < gap.start { break }
            if time < gap.end { return nil }
            offset = offset + gap.duration
        }
        return offset
    }

    /// The parts of `start..<end` that are kept, each with its offset. A buffer that runs into a
    /// pause is cut where the pause starts; one that runs out of a pause starts where it ends.
    func pieces(start: CMTime, end: CMTime) -> [Piece] {
        guard start.isNumeric, end.isNumeric, end > start else { return [] }
        var pieces: [Piece] = []
        var cursor = start
        var offset = CMTime.zero
        var boundaries = gaps
        if let pausedAt { boundaries.append(Gap(start: pausedAt, end: .positiveInfinity)) }
        for gap in boundaries {
            guard cursor < end else { break }
            if gap.end <= cursor {
                offset = offset + gap.duration
                continue
            }
            if cursor < gap.start {
                let pieceEnd = min(end, gap.start)
                pieces.append(Piece(start: cursor, end: pieceEnd, offset: offset))
            }
            guard gap.end.isNumeric else { return pieces }
            cursor = max(cursor, gap.end)
            offset = offset + gap.duration
        }
        if cursor < end { pieces.append(Piece(start: cursor, end: end, offset: offset)) }
        return pieces
    }
}

/// The recording's running time on the Mac's clock, leaving out time spent paused.
struct RecordingClock: Equatable {
    let started: Date
    private(set) var pausedTotal: TimeInterval = 0
    private(set) var pausedAt: Date?

    init(started: Date) {
        self.started = started
    }

    var isPaused: Bool { pausedAt != nil }

    mutating func pause(at date: Date) {
        guard pausedAt == nil else { return }
        pausedAt = date
    }

    mutating func resume(at date: Date) {
        guard let pausedAt else { return }
        pausedTotal += max(0, date.timeIntervalSince(pausedAt))
        self.pausedAt = nil
    }

    /// Time recorded so far: stands still while paused.
    func elapsed(at date: Date) -> TimeInterval {
        let end = pausedAt ?? date
        return max(0, end.timeIntervalSince(started) - pausedTotal)
    }

    /// How long the current pause has lasted.
    func pausedFor(at date: Date) -> TimeInterval {
        pausedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

/// Pause Recording from a menu, the phone or a Stream Deck key: state=on pauses, off resumes,
/// toggle (the default) flips it.
enum PauseRequest: String {
    case on, off, toggle

    /// `state` as a Stream Deck link sends it; anything else is a toggle.
    init(state: String?) {
        self = state.flatMap { PauseRequest(rawValue: $0.lowercased()) } ?? .toggle
    }

    /// Whether the recording should be paused after this request, or nil when there's nothing
    /// to do (not recording, or already that way).
    func target(isRecording: Bool, isPaused: Bool) -> Bool? {
        guard isRecording else { return nil }
        let wanted: Bool
        switch self {
        case .on: wanted = true
        case .off: wanted = false
        case .toggle: wanted = !isPaused
        }
        return wanted == isPaused ? nil : wanted
    }
}

/// Continue This Take: a second recording joined onto the end of the last one, file by file,
/// without re-encoding.
enum TakeJoin {
    enum Kind: String, CaseIterable {
        case program, clean, isoCamera, isoAudio
    }

    /// A recording's files.
    struct Files: Equatable {
        var program: URL
        var clean: URL?
        var isoCamera: URL?
        var isoAudio: URL?

        subscript(kind: Kind) -> URL? {
            switch kind {
            case .program: program
            case .clean: clean
            case .isoCamera: isoCamera
            case .isoAudio: isoAudio
            }
        }

        var all: [(kind: Kind, url: URL)] {
            Kind.allCases.compactMap { kind in self[kind].map { (kind, $0) } }
        }

        /// The same set of files for part `number` of a take: "<name> (part 2).mov" next to each.
        func part(_ number: Int) -> Files {
            func partURL(_ url: URL) -> URL {
                url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) (part \(number))")
                    .appendingPathExtension(url.pathExtension)
            }
            return Files(program: partURL(program), clean: clean.map(partURL), isoCamera: isoCamera.map(partURL),
                         isoAudio: isoAudio.map(partURL))
        }
    }

    struct AudioSpec: Equatable {
        let sampleRate: Double
        let channels: Int

        init(sampleRate: Double, channels: Int) {
            self.sampleRate = sampleRate
            self.channels = channels
        }

        init?(_ format: CMAudioFormatDescription?) {
            guard let format, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
            self.init(sampleRate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame))
        }

        var label: String {
            let rate = sampleRate.truncatingRemainder(dividingBy: 1000) == 0
                ? "\(Int(sampleRate / 1000)) kHz" : String(format: "%.1f kHz", sampleRate / 1000)
            return "\(rate) \(channels == 1 ? "mono" : channels == 2 ? "stereo" : "\(channels) channels")"
        }
    }

    /// What a recording's files were written as: the picture sizes, the frame rate and the sound.
    struct Format: Equatable {
        var size: CGSize
        var frameRate: Double?
        var audio: AudioSpec?
        var isoAudio: AudioSpec?
    }

    /// A plain reason the take can't be continued, or nil when the new part will match.
    static func mismatch(take: Format, now: Format) -> String? {
        if take.size != now.size {
            return "The camera picture changed from \(label(take.size)) to \(label(now.size)) since this take, so it can't be continued. Record a new take."
        }
        if let before = take.frameRate, let after = now.frameRate, abs(before - after) > 0.05 {
            return "The camera's frame rate changed from \(fps(before)) to \(fps(after)) fps since this take, so it can't be continued. Record a new take."
        }
        if take.audio != now.audio {
            return "The microphone changed (\(take.audio?.label ?? "no sound") then, \(now.audio?.label ?? "no sound") now), so this take can't be continued. Record a new take."
        }
        if let before = take.isoAudio, before != now.isoAudio {
            return "The microphone's channels changed (\(before.label) then, \(now.isoAudio?.label ?? "none") now), so this take can't be continued. Record a new take."
        }
        return nil
    }

    private static func label(_ size: CGSize) -> String { "\(Int(size.width))×\(Int(size.height))" }
    private static func fps(_ value: Double) -> String {
        value.rounded() == value ? "\(Int(value))" : String(format: "%.2f", value)
    }

    struct Job: Equatable {
        let kind: Kind
        /// The take's file first, then each part, in order.
        let parts: [URL]
        /// Where the joined file goes, replacing the take's file.
        let destination: URL
        /// Written here first; the take's file is replaced only once every file has joined.
        let temporary: URL
    }

    enum Refusal: Error, Equatable, LocalizedError {
        case formatChanged(String)
        case missing(String)

        var errorDescription: String? {
            switch self {
            case .formatChanged(let reason): reason
            case .missing(let name): "\(name) is missing"
            }
        }
    }

    /// Which files join: every file the take has, with the new part's matching file.
    static func plan(take: Files, takeFormat: Format, part: Files, partFormat: Format,
                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> Result<[Job], Refusal> {
        if let reason = mismatch(take: takeFormat, now: partFormat) { return .failure(.formatChanged(reason)) }
        var jobs: [Job] = []
        for (kind, destination) in take.all {
            // A file the take has but the part doesn't (or the other way round) can't line up.
            guard let partURL = part[kind] else { return .failure(.missing("The new part's \(kind.title) file")) }
            for url in [destination, partURL] where !exists(url) {
                return .failure(.missing(url.lastPathComponent))
            }
            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.deletingPathExtension().lastPathComponent) (joining)")
                .appendingPathExtension(destination.pathExtension)
            jobs.append(Job(kind: kind, parts: [destination, partURL], destination: destination, temporary: temporary))
        }
        if let extra = part.all.first(where: { take[$0.kind] == nil }) {
            return .failure(.missing("The take's \(extra.kind.title) file"))
        }
        return .success(jobs)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Joins every job's parts into its temporary file. Nothing the take already has is touched;
    /// on any failure the temporary files are removed and the error thrown.
    static func join(_ jobs: [Job]) async throws {
        do {
            for job in jobs { try await join(job.parts, to: job.temporary) }
        } catch {
            for job in jobs { try? FileManager.default.removeItem(at: job.temporary) }
            throw error
        }
    }

    /// Puts the joined files in place of the take's and removes the parts.
    static func commit(_ jobs: [Job]) throws {
        let fileManager = FileManager.default
        for job in jobs {
            _ = try fileManager.replaceItemAt(job.destination, withItemAt: job.temporary)
        }
        for job in jobs {
            for part in job.parts.dropFirst() { try? fileManager.removeItem(at: part) }
        }
    }

    /// One file from several, end to end, passed through as they are (no re-encoding). Each part
    /// takes up its whole length on every track, so sound and picture line up at each join.
    static func join(_ parts: [URL], to output: URL) async throws {
        try? FileManager.default.removeItem(at: output)
        let composition = AVMutableComposition()
        // The n-th track of a type in each part joins the n-th track of that type in the first.
        var tracks: [String: AVMutableCompositionTrack] = [:]
        var cursor = CMTime.zero
        for url in parts {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration)
            var seen: [AVMediaType: Int] = [:]
            for track in try await asset.load(.tracks) {
                let type = track.mediaType
                let index = seen[type, default: 0]
                seen[type] = index + 1
                let key = "\(type.rawValue)#\(index)"
                if tracks[key] == nil {
                    guard url == parts.first,
                          let made = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { throw Failure("\(url.lastPathComponent) has a track the first part doesn't.") }
                    tracks[key] = made
                }
                let range = try await track.load(.timeRange)
                guard range.duration > .zero, let target = tracks[key] else { continue }
                try target.insertTimeRange(range, of: track, at: cursor + range.start)
            }
            cursor = cursor + duration
        }
        let type: AVFileType = output.pathExtension.lowercased() == "wav" ? .wav : .mov
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure("Couldn't start joining \(output.lastPathComponent).")
        }
        guard session.supportedFileTypes.contains(type) else {
            throw Failure("Joining \(type == .wav ? "WAV" : "movie") files isn't supported on this Mac.")
        }
        if #available(macOS 15, *) {
            try await session.export(to: output, as: type)
        } else {
            session.outputURL = output
            session.outputFileType = type
            await session.export()
            if let error = session.error { throw error }
        }
    }
}

extension TakeJoin.Kind {
    var title: String {
        switch self {
        case .program: "recording"
        case .clean: "clean copy"
        case .isoCamera: "ISO camera"
        case .isoAudio: "ISO audio"
        }
    }
}
