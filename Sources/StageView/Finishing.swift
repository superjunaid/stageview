import AppKit
import AVFoundation
import CoreImage
import Vision

/// Turns a raw take into a file ready to post, the way the Tyson Studio episodes were finished
/// (PodGlue skill: podcast-video-production): trim the dead air before the first word and after
/// the last, high-pass the voice at 80 Hz, bring it to a loudness target with peaks held under
/// -1.5 dB, and write captions and a transcript from the finished file. The original is kept.
enum Finishing {
    struct Result {
        let file: URL
        let trimmedStart: Double
        let trimmedEnd: Double
        let duration: Double
        /// Integrated loudness of the finished file, measured after writing it.
        let loudness: Double
        /// The first words heard in the finished file, as a check that nothing was clipped.
        let opening: String
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let sampleRate = 48_000.0

    /// The 9:16 version: none, the picture alone, or with captions burned in.
    enum Vertical: String, CaseIterable {
        case off, plain, captions
    }

    /// `kept` is Clean Up's edit (the parts of the take that stay, in take time): the take is
    /// finished as if it were only those parts, joined. Everything after (trim, loudness,
    /// captions, the vertical version) works on the joined timeline, and the times in the
    /// result are in it. Nil finishes the whole take. `language` is the script's ("ar").
    /// `preset` has the rest of the sound and the vertical version's look.
    static func finish(take: URL, to output: URL, loudnessTarget: Double, vertical: Vertical = .off,
                       kept: [ClosedRange<Double>]? = nil, language: String? = nil,
                       preset: FinishingPreset = .builtIn) async throws -> Result {
        guard #available(macOS 26, *) else { throw Failure("Finishing needs macOS 26 or later.") }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let asset = AVURLAsset(url: take)
        let kept = kept.flatMap { $0.isEmpty ? nil : $0 }
        let length = try await asset.load(.duration).seconds
        let total = kept.map(Cleanup.length) ?? length

        // 1. Where the speaking starts and ends: from the transcript, then refined on the audio.
        // With cuts, the kept parts are joined first (a short crossfade at each join), so
        // everything from here on is measured on what's kept.
        let original = try await readMono(asset)
        let samples = kept.map { Cleanup.splice(original, kept: $0, sampleRate: sampleRate) } ?? original
        // Find the speech in the same aligned samples, so trim points and audio share one clock.
        let speechURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: speechURL) }
        try writePCM(samples, to: speechURL)
        let speech = try await Transcription.segments(ofAudio: speechURL, language: language)
        guard let first = speech.first, let last = speech.last else {
            throw Failure("No speech was found in this take.")
        }
        let start = trimIn(samples, speechStart: first.start)
        let end = min(total, trimOut(samples, speechEnd: last.end, total: total))
        guard end - start > 1 else { throw Failure("The take is too short to finish.") }

        // 2. Clean the voice: high-pass, loudness, peak ceiling. Stereo, the same on both sides.
        let from = Int(start * sampleRate), to = min(samples.count, Int(end * sampleRate))
        var voice = Array(samples[from..<to])
        highPass(&voice, cutoff: preset.highPass.cutoffHz)
        // Gain to the target, limit the peaks, measure again and correct: limiting loud moments
        // pulls the overall level down a little, so repeat until it's on target.
        let measured = Loudness.integrated(left: voice, right: voice)
        var gain = Float(pow(10, (loudnessTarget - measured) / 20))
        if !gain.isFinite || measured < -69 { gain = 1 }
        var cleaned = voice
        for _ in 0..<4 {
            cleaned = voice.map { $0 * gain }
            // Sample peaks half a dB lower keep the true peak under its ceiling (-2 dB for about -1.5 dBTP).
            limit(&cleaned, ceilingDB: preset.loudness.truePeakDb - 0.5)
            let error = loudnessTarget - Loudness.integrated(left: cleaned, right: cleaned)
            if abs(error) < 0.2 || measured < -69 { break }
            gain *= Float(pow(10, error / 20))
        }
        // Uncompressed in between, so the audio is encoded once, by the final export. (An AAC file
        // here would add its start-up padding and put the sound about 45 ms behind the picture.)
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        try writeStereoPCM(cleaned, to: audioURL)

        // 3. One encode: the trimmed picture with the cleaned audio.
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                end: CMTime(seconds: end, preferredTimescale: 600))
        let composition = try await compose(video: asset, range: range, audio: audioURL, kept: kept)
        try await export(composition, videoComposition: nil, to: output)

        // 4. Captions and transcript from the finished file, and measure what was made.
        let base = output.deletingPathExtension()
        let finishedSegments = try await Transcription.segments(of: output, language: language)
        try Transcription.plainText(finishedSegments).write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        try Transcription.subtitles(finishedSegments).write(to: base.appendingPathExtension("srt"), atomically: true, encoding: .utf8)

        // 5. The 9:16 version, from the same composition (not from the finished file, so it's
        //    still one encode), framed on the face, with captions three words at a time.
        if vertical != .off {
            let faceX = await faceCenter(in: output)
            let captions = vertical == .captions ? VerticalFrame.captions(from: finishedSegments, style: preset.captions) : []
            let frame = try await VerticalFrame.videoComposition(for: composition, faceX: faceX, captions: captions, preset: preset)
            try await export(composition, videoComposition: frame, to: verticalFile(for: output))
        }

        let finishedAsset = AVURLAsset(url: output)
        let stereo = try await readStereo(finishedAsset)
        return Result(
            file: output,
            trimmedStart: start,
            trimmedEnd: total - end,
            duration: try await finishedAsset.load(.duration).seconds,
            loudness: Loudness.integrated(left: stereo.left, right: stereo.right),
            opening: finishedSegments.first.map { $0.text.split(separator: " ").prefix(6).joined(separator: " ") } ?? "")
    }

    /// The 9:16 version sits next to the finished file.
    static func verticalFile(for output: URL) -> URL {
        output.deletingLastPathComponent()
            .appendingPathComponent("\(output.deletingPathExtension().lastPathComponent) (Vertical).mp4")
    }

    /// Where the speaker's face sits across the take (0 to 1 from the left): the median over a
    /// dozen frames, so the 9:16 window holds still (as eyeline.py's anchor did). Centre if none.
    static func faceCenter(in movie: URL) async -> Double {
        let asset = AVURLAsset(url: movie)
        guard let duration = try? await asset.load(.duration).seconds, duration > 0 else { return 0.5 }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        var centers: [Double] = []
        for index in 0..<12 {
            let time = CMTime(seconds: duration * (Double(index) + 0.5) / 12, preferredTimescale: 600)
            guard let (image, _) = try? await generator.image(at: time) else { continue }
            let request = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            if let face = request.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
                centers.append(face.boundingBox.midX)
            }
        }
        guard !centers.isEmpty else { return 0.5 }
        return centers.sorted()[centers.count / 2]
    }

    // MARK: Trim points (port of onset.py)

    /// 25 ms RMS levels, in dB, from `from` to `to` seconds.
    private static func levels(_ samples: [Float], from: Double, to: Double) -> [Double] {
        let window = Int(0.025 * sampleRate)
        let lo = max(0, Int(from * sampleRate)), hi = min(samples.count, Int(to * sampleRate))
        return stride(from: lo, to: max(lo, hi - window), by: window).map { start in
            var sum: Float = 0
            for i in start..<(start + window) { sum += samples[i] * samples[i] }
            // Scaled like 16-bit samples, as onset.py measured them.
            return 20 * log10(Double(sqrt(sum / Float(window))) * 32_768 + 1)
        }
    }

    private static func quietThreshold(_ db: [Double]) -> Double {
        guard !db.isEmpty else { return 0 }
        return db.sorted()[Int(Double(db.count - 1) * 0.1)] + 10
    }

    /// Walks back from just after the first word to the last ≥0.3 s quiet stretch, then backs off 0.35 s.
    static func trimIn(_ samples: [Float], speechStart: Double) -> Double {
        let lo = max(0, speechStart - 3), hi = speechStart + 1
        let db = levels(samples, from: lo, to: hi)
        guard !db.isEmpty else { return 0 }
        let threshold = quietThreshold(db)
        var j = min(db.count - 1, Int((speechStart - lo + 0.5) / 0.025)), run = 0
        var onset = lo
        while j > 0 {
            run = db[j] < threshold ? run + 1 : 0
            if run >= 12 {
                onset = lo + Double(j + 12) * 0.025
                break
            }
            j -= 1
        }
        return max(0, onset - 0.35)
    }

    /// The mirror image at the end: forward from just before the last word to a ≥0.3 s quiet stretch, plus a 0.5 s tail.
    static func trimOut(_ samples: [Float], speechEnd: Double, total: Double) -> Double {
        let lo = max(0, speechEnd - 1), hi = min(total, speechEnd + 3)
        let db = levels(samples, from: lo, to: hi)
        guard !db.isEmpty else { return total }
        let threshold = quietThreshold(db)
        var j = max(0, Int((speechEnd - lo - 0.5) / 0.025)), run = 0
        var offset = hi
        while j < db.count {
            run = db[j] < threshold ? run + 1 : 0
            if run >= 12 {
                offset = lo + Double(j - 11) * 0.025
                break
            }
            j += 1
        }
        return min(total, offset + 0.5)
    }

    // MARK: Audio processing

    /// Second-order Butterworth high-pass, like ffmpeg's highpass filter.
    static func highPass(_ x: inout [Float], cutoff: Double) {
        let w = 2 * Double.pi * cutoff / sampleRate, q = 1 / 2.0.squareRoot()
        let alpha = sin(w) / (2 * q), cosw = cos(w), a0 = 1 + alpha
        let b0 = (1 + cosw) / 2 / a0, b1 = -(1 + cosw) / a0, b2 = b0
        let a1 = -2 * cosw / a0, a2 = (1 - alpha) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let input = Double(x[i])
            let y = b0 * input + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = input; y2 = y1; y1 = y
            x[i] = Float(y)
        }
    }

    /// Look-ahead peak limiter: never above the ceiling, ducking just before a peak and
    /// recovering over about 80 ms.
    static func limit(_ x: inout [Float], ceilingDB: Double) {
        let ceiling = Float(pow(10, ceilingDB / 20))
        let count = x.count, lookahead = Int(0.005 * sampleRate)
        let needed = x.map { abs($0) > ceiling ? ceiling / abs($0) : Float(1) }
        // Lowest gain needed over the next 5 ms (sliding-window minimum).
        var target = [Float](repeating: 1, count: count)
        var window: [Int] = []
        var head = 0
        for i in stride(from: count - 1, through: 0, by: -1) {
            while window.count > head, needed[window[window.count - 1]] >= needed[i] { window.removeLast() }
            window.append(i)
            while window[head] > i + lookahead { head += 1 }
            target[i] = needed[window[head]]
        }
        let release = Float(exp(-1 / (0.08 * sampleRate)))
        var gain: Float = 1
        for i in 0..<count {
            gain = target[i] < gain ? target[i] : target[i] - (target[i] - gain) * release
            x[i] = max(-ceiling, min(ceiling, x[i] * gain))
        }
    }

    // MARK: Files

    private static let floatSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: sampleRate,
    ]

    static func read(_ asset: AVAsset, channels: Int) async throws -> [Float] {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure("This take has no audio.")
        }
        let reader = try AVAssetReader(asset: asset)
        var settings = floatSettings
        settings[AVNumberOfChannelsKey] = channels
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Couldn't read the audio.") }
        var samples: [Float] = []
        var aligned = false
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            // The audio track can start a little after the picture (the first microphone buffer
            // lands just after the first frame). Pad so sample 0 is time 0 and the two stay in sync.
            if !aligned {
                aligned = true
                let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                if start.isFinite, start > 0 {
                    samples = [Float](repeating: 0, count: Int((start * sampleRate).rounded()) * channels)
                }
            }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            samples += chunk
        }
        return samples
    }

    /// The take's words and when each was said, heard from the same aligned audio Finishing
    /// cuts, so word times and cut points share one clock (for Clean Up).
    static func words(of take: URL, language: String? = nil) async throws -> [Cleanup.Word] {
        let samples = try await readMono(AVURLAsset(url: take))
        let speechURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: speechURL) }
        try writePCM(samples, to: speechURL)
        let segments = try await Transcription.segments(ofAudio: speechURL, language: language)
        return segments.flatMap { segment in
            segment.words.isEmpty
                ? [Cleanup.Word(start: segment.start, end: segment.end, text: segment.text)]
                : segment.words.map { Cleanup.Word(start: $0.start, end: $0.end, text: $0.text) }
        }
    }

    static func readMono(_ asset: AVAsset) async throws -> [Float] {
        try await read(asset, channels: 1)
    }

    private static func readStereo(_ asset: AVAsset) async throws -> (left: [Float], right: [Float]) {
        let interleaved = try await read(asset, channels: 2)
        let frames = interleaved.count / 2
        var left = [Float](repeating: 0, count: frames), right = left
        for i in 0..<frames {
            left[i] = interleaved[2 * i]
            right[i] = interleaved[2 * i + 1]
        }
        return (left, right)
    }

    /// Uncompressed mono, for speech recognition.
    static func writePCM(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw Failure("Couldn't prepare the audio.") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    /// Mono voice written as uncompressed stereo, the same on both sides.
    private static func writeStereoPCM(_ voice: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let chunk = 48_000
        var position = 0
        while position < voice.count {
            let count = min(chunk, voice.count - position)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else { throw Failure("Couldn't write the audio.") }
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(format.channelCount) {
                voice.withUnsafeBufferPointer { channels[channel].update(from: $0.baseAddress! + position, count: count) }
            }
            try file.write(from: buffer)
            position += count
        }
    }

    /// The picture for `range` with `audio` under it. With `kept`, `range` is on the joined
    /// timeline and the picture is put together from the kept parts of the take, hard cuts,
    /// without decoding anything (the export encodes once).
    static func compose(video asset: AVAsset, range: CMTimeRange, audio: URL,
                        kept: [ClosedRange<Double>]? = nil) async throws -> AVComposition {
        let composition = AVMutableComposition()
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first,
              let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Couldn't read the picture.") }
        if let kept {
            let wanted = range.start.seconds...range.end.seconds
            for piece in Cleanup.pieces(of: wanted, kept: kept) {
                try video.insertTimeRange(CleanupRender.timeRange(piece.source), of: sourceVideo,
                                          at: CMTime(seconds: piece.at, preferredTimescale: CleanupRender.timescale))
            }
        } else {
            try video.insertTimeRange(range, of: sourceVideo, at: .zero)
        }
        video.preferredTransform = try await sourceVideo.load(.preferredTransform)
        let audioAsset = AVURLAsset(url: audio)
        guard let cleaned = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw Failure("Couldn't read the cleaned audio.")
        }
        let audioLength = try await audioAsset.load(.duration)
        try sound.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(audioLength, range.duration)),
                                  of: cleaned, at: .zero)
        return composition
    }

    static func export(_ composition: AVComposition, videoComposition: AVVideoComposition?, to output: URL) async throws {
        try? FileManager.default.removeItem(at: output)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw Failure("Couldn't start the export.")
        }
        session.videoComposition = videoComposition
        if #available(macOS 15, *) {
            try await session.export(to: output, as: .mp4)
        } else {
            session.outputURL = output
            session.outputFileType = .mp4
            await session.export()
            if let error = session.error { throw error }
        }
    }
}

/// Integrated loudness (ITU-R BS.1770-4 / EBU R128) for 48 kHz audio.
enum Loudness {
    private struct Biquad {
        let b0, b1, b2, a1, a2: Double
        func run(_ x: [Float]) -> [Double] {
            var out = [Double](repeating: 0, count: x.count)
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for i in x.indices {
                let input = Double(x[i])
                let y = b0 * input + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                x2 = x1; x1 = input; y2 = y1; y1 = y
                out[i] = y
            }
            return out
        }
    }

    // K-weighting at 48 kHz: a high-shelf "head" filter, then the RLB high-pass.
    private static let shelf = Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                                      a1: -1.69065929318241, a2: 0.73248077421585)
    private static let rlb = (b0: 1.0, b1: -2.0, b2: 1.0, a1: -1.99004745483398, a2: 0.99007225036621)

    private static func weighted(_ x: [Float]) -> [Double] {
        let first = shelf.run(x).map(Float.init)
        return Biquad(b0: rlb.b0, b1: rlb.b1, b2: rlb.b2, a1: rlb.a1, a2: rlb.a2).run(first)
    }

    /// LUFS, gated: 400 ms blocks every 100 ms, absolute gate -70, relative gate -10.
    static func integrated(left: [Float], right: [Float]) -> Double {
        let l = weighted(left), r = weighted(right)
        let block = Int(0.4 * Finishing.sampleRate), step = Int(0.1 * Finishing.sampleRate)
        guard l.count >= block else { return -70 }
        var powers: [Double] = []
        for start in stride(from: 0, through: l.count - block, by: step) {
            var sum = 0.0
            for i in start..<(start + block) { sum += l[i] * l[i] + r[i] * r[i] }
            powers.append(sum / Double(block))
        }
        func lufs(_ power: Double) -> Double { -0.691 + 10 * log10(max(power, 1e-12)) }
        let absolute = powers.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return -70 }
        let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let gated = absolute.filter { lufs($0) > relativeGate }
        return lufs(gated.reduce(0, +) / Double(max(gated.count, 1)))
    }
}

/// Builds the 9:16 picture: a full-height window centred on the face, scaled to 1080×1920,
/// with captions three words at a time at y = 1480 (the skill's 9:16 layout).
enum VerticalFrame {
    struct Caption {
        let start: Double
        let end: Double
        let text: String
    }

    static let size = CGSize(width: 1080, height: 1920)

    /// Three words per caption, breaking early at a sentence end or a pause.
    static func captions(from segments: [Transcription.Segment],
                         style: FinishingPreset.Captions = FinishingPreset.builtIn.captions) -> [Caption] {
        let words = segments.flatMap { segment in
            segment.words.isEmpty ? [Transcription.Word(start: segment.start, end: segment.end, text: segment.text)] : segment.words
        }
        var captions: [Caption] = []
        var chunk: [Transcription.Word] = []
        func flush() {
            guard let first = chunk.first, let last = chunk.last else { return }
            captions.append(Caption(start: first.start, end: last.end + style.holdAfterSeconds, text: chunk.map(\.text).joined(separator: " ")))
            chunk = []
        }
        for (index, word) in words.enumerated() {
            chunk.append(word)
            let next = index + 1 < words.count ? words[index + 1] : nil
            let sentenceEnd = word.text.last.map { ".!?".contains($0) } ?? false
            if chunk.count == style.wordsPerChunk || sentenceEnd || next.map({ $0.start - word.end > style.breakOnPauseSeconds }) ?? true { flush() }
        }
        flush()
        // A caption stays up until the next one starts, if that's soon.
        for i in captions.indices.dropLast() where captions[i + 1].start - captions[i].end < 0.5 {
            captions[i] = Caption(start: captions[i].start, end: captions[i + 1].start, text: captions[i].text)
        }
        return captions
    }

    static func videoComposition(for composition: AVComposition, faceX: Double,
                                 captions: [Caption], preset: FinishingPreset = .builtIn) async throws -> AVVideoComposition {
        let images = captions.map { image(for: $0.text, style: preset.captions) }
        let centerY = preset.vertical.captionCenterYPx
        let starts = captions.map(\.start)
        let videoComposition = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
            let source = request.sourceImage
            let extent = source.extent
            let cropWidth = extent.height * size.width / size.height
            let x = min(max(extent.minX + extent.width * faceX - cropWidth / 2, extent.minX), extent.maxX - cropWidth)
            let scale = size.width / cropWidth
            var frame = source.cropped(to: CGRect(x: x, y: extent.minY, width: cropWidth, height: extent.height))
                .transformed(by: CGAffineTransform(translationX: -x, y: -extent.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale)))

            let time = request.compositionTime.seconds
            if let index = starts.lastIndex(where: { $0 <= time }), time < captions[index].end, let caption = images[index] {
                // Centred at y = 1480 or so from the top (Core Image counts from the bottom).
                let y = size.height - centerY - caption.extent.height / 2
                frame = caption.transformed(by: CGAffineTransform(translationX: (size.width - caption.extent.width) / 2, y: y))
                    .composited(over: frame)
            }
            request.finish(with: frame.cropped(to: CGRect(origin: .zero, size: size)), context: nil)
        }
        videoComposition.renderSize = size
        return videoComposition
    }

    /// White bold text with a dark outline and shadow, up to two lines across 960 px.
    static func image(for text: String, style: FinishingPreset.Captions = FinishingPreset.builtIn.captions) -> CIImage? {
        let font = NSFont.systemFont(ofSize: style.font.sizePx, weight: .heavy)
        let color = FinishingPreset.color(style.color) ?? .white
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let shadow = NSShadow()
        shadow.shadowColor = (FinishingPreset.color(style.shadow.color) ?? .black).withAlphaComponent(style.shadow.opacity)
        shadow.shadowBlurRadius = style.shadow.blurPx
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        let fill = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph, .shadow: shadow,
        ])
        let outline = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
            .strokeColor: FinishingPreset.color(style.outline.color) ?? .black, .strokeWidth: 9,
        ])
        let width = style.maxWidthPx
        let bounds = fill.boundingRect(with: NSSize(width: width, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = ceil(bounds.height) + 40
        guard let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let rect = NSRect(x: 0, y: 20, width: width, height: ceil(bounds.height))
        outline.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        fill.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { CIImage(cgImage: $0) }
    }
}
