import AppKit
import AVFoundation
import CoreImage
import Vision

/// Makes a trailer's files from the original take, the way Finishing makes a finished file: the
/// bites' time ranges put together in a composition (nothing decoded for the picture), the sound
/// built once (each bite high-passed, levelled, with a 12 ms fade at each edge, an optional music
/// bed ducked 13 dB under speech, -14 LUFS with peaks under -1.5 dBTP), and one encode per file:
/// 16:9 and 9:16 (framed on the face), both with short captions and an end card. The take is
/// only read.
enum TrailerRender {
    struct Output {
        let landscape: URL
        let vertical: URL
        let duration: Double
        /// Integrated loudness of the 16:9 file, measured after writing it.
        let loudness: Double
    }

    static let sampleRate = Finishing.sampleRate
    static let loudnessTarget = -14.0
    static let landscapeSize = CGSize(width: 1920, height: 1080)
    /// Speech level each bite is brought to before mastering (its loudest 40% of samples, RMS).
    static let speechRMS: Float = 0.1
    /// The music bed: its RMS before ducking, how far it ducks under speech and how smoothly.
    static let bedRMSdB = -17.5
    static let duckDB = -13.0
    static let duckLead = 0.05
    static let duckSmoothing = 0.18

    // MARK: Timing

    /// A bite's samples in the take, and where they land in the trailer (sample-exact, so picture
    /// and sound are cut at the same instants).
    struct Piece: Equatable {
        let source: Range<Int>
        let at: Int
    }

    static func pieces(_ bites: [Trailer.Bite]) -> [Piece] {
        var at = 0
        return bites.map { bite in
            let from = max(0, Int((bite.start * sampleRate).rounded()))
            let to = max(from, Int((bite.end * sampleRate).rounded()))
            defer { at += to - from }
            return Piece(source: from..<to, at: at)
        }
    }

    static func seconds(_ samples: Int) -> CMTime { CMTime(value: CMTimeValue(samples), timescale: CMTimeScale(sampleRate)) }

    // MARK: Sound

    /// The bites end to end: each high-passed at 80 Hz, brought to the same speech level, with a
    /// short fade at each edge so no cut clicks.
    static func voice(_ samples: [Float], bites: [Trailer.Bite]) -> [Float] {
        var output: [Float] = []
        let preroll = Int(0.2 * sampleRate)
        for (bite, piece) in zip(bites, pieces(bites)) {
            let lo = min(samples.count, piece.source.lowerBound), hi = min(samples.count, piece.source.upperBound)
            let from = max(0, lo - preroll)
            var chunk = Array(samples[from..<hi])
            Finishing.highPass(&chunk, cutoff: 80)
            chunk.removeFirst(lo - from)
            // Short of the take's end: pad, so the sound stays as long as the picture.
            if chunk.count < piece.source.count { chunk += [Float](repeating: 0, count: piece.source.count - chunk.count) }
            level(&chunk, to: speechRMS)
            fade(&chunk, in: max(Trailer.fade, bite.fadeIn), out: max(Trailer.fade, bite.fadeOut))
            output += chunk
        }
        return output
    }

    /// Scales so the loudest 40% of samples sit at `target` RMS (PodGlue's level_speech).
    static func level(_ x: inout [Float], to target: Float) {
        guard !x.isEmpty else { return }
        let magnitudes = x.map(abs).sorted()
        let floor = max(magnitudes[Int(Double(magnitudes.count - 1) * 0.6)], 1e-6)
        var sum: Float = 0, count = 0
        for value in x where abs(value) >= floor {
            sum += value * value
            count += 1
        }
        guard count > 0 else { return }
        let rms = (sum / Float(count)).squareRoot()
        guard rms > 1e-6 else { return }
        let gain = target / rms
        for i in x.indices { x[i] *= gain }
    }

    static func fade(_ x: inout [Float], in fadeIn: Double, out fadeOut: Double) {
        let a = min(x.count, Int(fadeIn * sampleRate)), b = min(x.count, Int(fadeOut * sampleRate))
        for i in 0..<a { x[i] *= Float(i) / Float(a) }
        for i in 0..<b { x[x.count - 1 - i] *= Float(i) / Float(b) }
    }

    /// 1 away from speech, -13 dB under it (from 50 ms before), smoothed over 180 ms.
    static func duckEnvelope(count: Int, speech: [ClosedRange<Double>]) -> [Float] {
        let ducked = Float(pow(10, duckDB / 20))
        var envelope = [Float](repeating: 1, count: count)
        for range in speech {
            let a = max(0, Int((range.lowerBound - duckLead) * sampleRate)), b = min(count, Int(range.upperBound * sampleRate))
            if a < b { for i in a..<b { envelope[i] = ducked } }
        }
        // Moving average, centred.
        let k = max(1, Int(duckSmoothing * sampleRate))
        var prefix = [Double](repeating: 0, count: count + 1)
        for i in 0..<count { prefix[i + 1] = prefix[i] + Double(envelope[i]) }
        var smoothed = envelope
        for i in 0..<count {
            let lo = max(0, i - k / 2), hi = min(count, i + k / 2 + 1)
            smoothed[i] = Float((prefix[hi] - prefix[lo]) / Double(hi - lo))
        }
        return smoothed
    }

    /// The music under the whole trailer: at -17.5 dBFS RMS, faded in over 0.8 s and out over the
    /// last 1.6 s, ducked under speech.
    static func bed(_ music: (left: [Float], right: [Float]), count: Int, speech: [ClosedRange<Double>]) -> (left: [Float], right: [Float]) {
        let frames = min(count, music.left.count)
        guard frames > 0 else { return ([Float](repeating: 0, count: count), [Float](repeating: 0, count: count)) }
        var sum: Double = 0
        for i in 0..<music.left.count { sum += Double(music.left[i] * music.left[i] + music.right[i] * music.right[i]) / 2 }
        let rms = (sum / Double(music.left.count)).squareRoot()
        let gain = Float(pow(10, bedRMSdB / 20) / max(rms, 1e-9))
        let envelope = duckEnvelope(count: count, speech: speech)
        let fadeIn = min(frames, Int(0.8 * sampleRate)), fadeOut = min(count, Int(1.6 * sampleRate))
        // A file shorter than the trailer ends with a short fade, not a click.
        let tail = min(frames, Int(0.04 * sampleRate))
        var left = [Float](repeating: 0, count: count), right = left
        for i in 0..<frames {
            var g = gain * envelope[i]
            if i < fadeIn { g *= Float(i) / Float(fadeIn) }
            if i >= count - fadeOut { g *= Float(count - i) / Float(fadeOut) }
            if frames < count, i >= frames - tail { g *= Float(frames - i) / Float(tail) }
            left[i] = music.left[i] * g
            right[i] = music.right[i] * g
        }
        return (left, right)
    }

    /// Voice (mono) and the optional bed, mixed and mastered: gain to -14 LUFS, then peaks held
    /// under -2 dB sample peak (about -1.5 dBTP), measured again and corrected.
    static func master(voice: [Float], bed: (left: [Float], right: [Float])?, count: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: count), right = left
        for i in 0..<min(count, voice.count) {
            left[i] = voice[i]
            right[i] = voice[i]
        }
        if let bed {
            for i in 0..<min(count, bed.left.count) {
                left[i] += bed.left[i]
                right[i] += bed.right[i]
            }
        }
        let measured = Loudness.integrated(left: left, right: right)
        guard measured > -69 else { return (left, right) }
        var gain = Float(pow(10, (loudnessTarget - measured) / 20))
        var outLeft = left, outRight = right
        for _ in 0..<4 {
            outLeft = left.map { $0 * gain }
            outRight = right.map { $0 * gain }
            Finishing.limit(&outLeft, ceilingDB: -2)
            Finishing.limit(&outRight, ceilingDB: -2)
            let error = loudnessTarget - Loudness.integrated(left: outLeft, right: outRight)
            if abs(error) < 0.2 { break }
            gain *= Float(pow(10, error / 20))
        }
        return (outLeft, outRight)
    }

    static func writeStereo(left: [Float], right: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        var position = 0
        while position < left.count {
            let count = min(48_000, left.count - position)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else { throw Finishing.Failure("Couldn't write the trailer's sound.") }
            buffer.frameLength = AVAudioFrameCount(count)
            left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress! + position, count: count) }
            right.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress! + position, count: count) }
            try file.write(from: buffer)
            position += count
        }
    }

    /// A music file as 48 kHz stereo.
    static func readMusic(_ url: URL) async throws -> (left: [Float], right: [Float]) {
        let interleaved = try await Finishing.read(AVURLAsset(url: url), channels: 2)
        let frames = interleaved.count / 2
        var left = [Float](repeating: 0, count: frames), right = left
        for i in 0..<frames {
            left[i] = interleaved[2 * i]
            right[i] = interleaved[2 * i + 1]
        }
        return (left, right)
    }

    // MARK: Picture

    /// The bites' picture from the take, end to end at the same sample-exact points as the sound,
    /// then `endCard` seconds of picture for the end card to cover, with `audio` under it all.
    static func composition(of asset: AVAsset, bites: [Trailer.Bite], audio: URL, endCard: Double) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        guard let source = try await asset.loadTracks(withMediaType: .video).first,
              let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Finishing.Failure("Couldn't read the take's picture.") }
        let available = try await source.load(.timeRange)
        var end = 0
        for piece in pieces(bites) {
            let range = CMTimeRange(start: seconds(piece.source.lowerBound), duration: seconds(piece.source.count))
            let usable = range.intersection(available)
            if usable.duration > .zero {
                try video.insertTimeRange(usable, of: source, at: seconds(piece.at) + (usable.start - range.start))
            }
            end = piece.at + piece.source.count
        }
        if endCard > 0 {
            // Any picture will do: the end card covers it. The last bite's, from its start.
            let length = seconds(Int(endCard * sampleRate))
            var start = bites.last.map { seconds(Int($0.start * sampleRate)) } ?? .zero
            if start + length > available.end { start = CMTimeMaximum(available.start, available.end - length) }
            try video.insertTimeRange(CMTimeRange(start: start, duration: length).intersection(available), of: source, at: seconds(end))
        }
        video.preferredTransform = try await source.load(.preferredTransform)
        let audioAsset = AVURLAsset(url: audio)
        guard let track = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw Finishing.Failure("Couldn't read the trailer's sound.")
        }
        try sound.insertTimeRange(try await track.load(.timeRange), of: track, at: .zero)
        return composition
    }

    /// Where the face sits (0 to 1 from the left) in each bite: the median of a few frames, so
    /// the 9:16 window holds still within a bite and follows the speaker between bites. Bites
    /// with no face found use the others' median (or the centre).
    static func faceCenters(in take: URL, bites: [Trailer.Bite]) async -> [Double] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        var perBite: [Double?] = []
        for bite in bites {
            var centers: [Double] = []
            for share in [0.25, 0.5, 0.75] {
                let time = CMTime(seconds: bite.start + bite.duration * share, preferredTimescale: 600)
                guard let (image, _) = try? await generator.image(at: time) else { continue }
                let request = VNDetectFaceRectanglesRequest()
                try? VNImageRequestHandler(cgImage: image).perform([request])
                if let face = request.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
                    centers.append(face.boundingBox.midX)
                }
            }
            perBite.append(centers.isEmpty ? nil : centers.sorted()[centers.count / 2])
        }
        let found = perBite.compactMap { $0 }.sorted()
        let overall = found.isEmpty ? 0.5 : found[found.count / 2]
        // Small differences are the head moving, not the speaker moving: hold the frame still.
        return perBite.map { center in center.map { abs($0 - overall) < 0.04 ? overall : $0 } ?? overall }
    }

    enum Shape {
        case landscape
        /// 9:16, a full-height window centred on the face in each bite.
        case vertical(faceX: [Double])

        var size: CGSize {
            switch self {
            case .landscape: TrailerRender.landscapeSize
            case .vertical: VerticalFrame.size
            }
        }
    }

    /// The picture for one shape: the take scaled (16:9) or cropped on the face (9:16), the
    /// captions, then the end card, fading in over 0.3 s after the last bite.
    static func videoComposition(for composition: AVComposition, shape: Shape, bites: [Trailer.Bite],
                                 captions: [Trailer.Caption], title: String, line: String) async throws -> AVVideoComposition {
        let size = shape.size
        let images = captions.map { VerticalFrame.image(for: $0.text) }
        let starts = captions.map(\.start)
        var biteStarts: [Double] = []
        var at = 0.0
        for piece in pieces(bites) {
            biteStarts.append(at)
            at = Double(piece.at + piece.source.count) / sampleRate
        }
        let body = at
        let card = endCardImage(title: title, line: line, size: size)
        // Captions sit lower in 16:9 (a third of the way up from the bottom edge) than in 9:16.
        let captionY: CGFloat
        switch shape {
        case .landscape: captionY = 190
        case .vertical: captionY = size.height - 1480
        }
        let videoComposition = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
            let source = request.sourceImage
            let extent = source.extent
            let time = request.compositionTime.seconds
            var frame: CIImage
            switch shape {
            case .landscape:
                let scale = min(size.width / extent.width, size.height / extent.height)
                let width = extent.width * scale, height = extent.height * scale
                frame = source.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                    .concatenating(CGAffineTransform(translationX: (size.width - width) / 2, y: (size.height - height) / 2)))
                frame = frame.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
            case .vertical(let faceX):
                let biteIndex = max(0, (biteStarts.lastIndex { $0 <= time + 0.0001 } ?? 0))
                let center = faceX.isEmpty ? 0.5 : faceX[min(biteIndex, faceX.count - 1)]
                let cropWidth = extent.height * size.width / size.height
                let x = min(max(extent.minX + extent.width * center - cropWidth / 2, extent.minX), extent.maxX - cropWidth)
                let scale = size.width / cropWidth
                frame = source.cropped(to: CGRect(x: x, y: extent.minY, width: cropWidth, height: extent.height))
                    .transformed(by: CGAffineTransform(translationX: -x, y: -extent.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            }
            if time < body, let index = starts.lastIndex(where: { $0 <= time }), time < captions[index].end, let caption = images[index] {
                frame = caption.transformed(by: CGAffineTransform(translationX: (size.width - caption.extent.width) / 2,
                                                                  y: captionY - caption.extent.height / 2))
                    .composited(over: frame)
            }
            if time >= body, let card {
                let progress = min(1, (time - body) / 0.3)
                frame = frame.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": card, "inputTime": progress])
            }
            request.finish(with: frame.cropped(to: CGRect(origin: .zero, size: size)), context: nil)
        }
        videoComposition.renderSize = size
        return videoComposition
    }

    /// The end card: the title large and bold, white on near-black, with the optional line under it.
    static func endCardImage(title: String, line: String, size: CGSize) -> CIImage? {
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let textWidth = size.width * 0.84
        let portrait = size.height > size.width
        let titleText = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: portrait ? 96 : 100, weight: .heavy), .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ])
        let lineText = NSAttributedString(string: line, attributes: [
            .font: NSFont.systemFont(ofSize: portrait ? 48 : 46, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75), .paragraphStyle: paragraph,
        ])
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let titleBounds = titleText.boundingRect(with: NSSize(width: textWidth, height: size.height), options: options)
        let lineBounds = line.isEmpty ? .zero : lineText.boundingRect(with: NSSize(width: textWidth, height: size.height), options: options)
        let gap: CGFloat = line.isEmpty ? 0 : 36
        let block = ceil(titleBounds.height) + gap + ceil(lineBounds.height)
        let top = (size.height + block) / 2
        let x = (size.width - textWidth) / 2
        titleText.draw(with: NSRect(x: x, y: top - ceil(titleBounds.height), width: textWidth, height: ceil(titleBounds.height)), options: options)
        if !line.isEmpty {
            lineText.draw(with: NSRect(x: x, y: top - block, width: textWidth, height: ceil(lineBounds.height)), options: options)
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage().map { CIImage(cgImage: $0) }
    }

    // MARK: Render

    /// Writes the trailer's 16:9 and 9:16 files. Each is written next to its final name first and
    /// moved into place when done, so a failed render leaves nothing half made.
    static func render(take: URL, plan: Trailer.Plan, landscape: URL, vertical: URL) async throws -> Output {
        guard !plan.bites.isEmpty else { throw Finishing.Failure("The trailer has no bites.") }
        let asset = AVURLAsset(url: take)
        let samples = try await Finishing.readMono(asset)
        try Task.checkCancellation()
        let voice = voice(samples, bites: plan.bites)
        let endCard = Int(Trailer.endCard * sampleRate)
        let count = voice.count + endCard
        var speech: [ClosedRange<Double>] = []
        for (bite, piece) in zip(plan.bites, pieces(plan.bites)) {
            let at = Double(piece.at) / sampleRate
            speech.append((at + bite.speechStart - bite.start)...(at + bite.speechEnd - bite.start))
        }
        var music: (left: [Float], right: [Float])?
        if let file = plan.music {
            music = bed(try await readMusic(file), count: count, speech: speech)
        }
        let mixed = master(voice: voice, bed: music, count: count)
        try Task.checkCancellation()

        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        try writeStereo(left: mixed.left, right: mixed.right, to: audioURL)
        let composition = try await composition(of: asset, bites: plan.bites, audio: audioURL, endCard: Trailer.endCard)
        let captions = Trailer.captions(for: plan.bites)
        let faces = await faceCenters(in: take, bites: plan.bites)

        try FileManager.default.createDirectory(at: landscape.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vertical.deletingLastPathComponent(), withIntermediateDirectories: true)
        for (shape, output) in [(Shape.landscape, landscape), (Shape.vertical(faceX: faces), vertical)] {
            try Task.checkCancellation()
            let frame = try await videoComposition(for: composition, shape: shape, bites: plan.bites, captions: captions,
                                                   title: plan.title, line: plan.endCardText)
            let partial = output.deletingLastPathComponent()
                .appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial.mp4")
            defer { try? FileManager.default.removeItem(at: partial) }
            try await Finishing.export(composition, videoComposition: frame, to: partial)
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: partial, to: output)
        }

        let made = AVURLAsset(url: landscape)
        let stereo = try await Finishing.read(made, channels: 2)
        var left: [Float] = [], right: [Float] = []
        left.reserveCapacity(stereo.count / 2)
        right.reserveCapacity(stereo.count / 2)
        for i in stride(from: 0, to: stereo.count - 1, by: 2) {
            left.append(stereo[i])
            right.append(stereo[i + 1])
        }
        return Output(landscape: landscape, vertical: vertical, duration: try await made.load(.duration).seconds,
                      loudness: Loudness.integrated(left: left, right: right))
    }
}
