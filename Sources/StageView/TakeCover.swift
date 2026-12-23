import AVFoundation
import CoreImage
import Vision

// A cover still for every starred take: the frame where the presenter looks best (face in frame,
// sharp, facing the camera, eyes open, not mid-word), written as "<title> (Cover).jpg" next to
// the finished MP4. Everything here runs on this Mac with Vision; the recordings are only read.
//
// It works in three steps, the middle two pure and tested without footage:
//   1. `CoverAnalyzer` reads the take at about 10 frames a second, at a reduced size, and
//      measures every face it finds (`CoverFrame`).
//   2. `CoverTracker` locks onto the presenter (the face nearest the middle over the first
//      seconds) and follows that one face from frame to frame.
//   3. `CoverRanker` scores the presenter's frames and picks one, or says why there's none.
// Then the winning frame is taken again from the file at full size, at its exact time.

// MARK: - Observations

/// One face in one sampled frame, as Vision measured it.
struct CoverFace: Equatable {
    /// Normalized 0 to 1, bottom-left origin (Vision's).
    var box: CGRect
    /// VNDetectFaceCaptureQualityRequest's score, 0 to 1 (sharpness, light, expression, pose).
    var quality: Double
    /// Each eye's height over its width, from the eye's landmark outline. Nil when not found.
    var leftEye: Double?
    var rightEye: Double?
    /// How far the mouth corners sit above the lips' centre line, over the mouth's width.
    /// Above zero is a smile.
    var smile: Double = 0
    /// The inner lips' opening, height over width: wide open is mid-word.
    var mouthOpen: Double = 0
    /// Radians. Turned away (yaw), tilted (roll), looking up or down (pitch).
    var yaw: Double = 0
    var roll: Double = 0
    /// Above zero is the head tipped down.
    var pitch: Double = 0
}

/// One sampled frame: its time in the recording and every face in it.
struct CoverFrame: Equatable {
    var time: Double
    var faces: [CoverFace]
}

/// The presenter's face in one frame (nil when not seen), with how many other faces were there.
struct CoverCandidate: Equatable {
    var time: Double
    var presenter: CoverFace?
    var otherFaces: Int
}

// MARK: - Tracking one person

/// Locks onto the presenter and follows that one face, so another person's smile can't win.
/// Pure: frames in, the presenter's face per frame out.
struct CoverTracker {
    /// Seconds from the first face seen during which the presenter is chosen.
    var acquireSeconds = 3.0
    /// A face is the same person as last time when the boxes overlap this much...
    var minimumIoU = 0.2
    /// ...or its centre moved less than this many face widths and it's about the same size.
    var maximumShift = 0.6
    var sizeRange = 0.6...1.6
    /// After this long without the presenter, the track is lost and has to be found again.
    var tolerateMissing = 1.5
    /// Finding the presenter again: the face must be seen this many frames running, near where
    /// the presenter has been and about their size, before it's trusted.
    var confirmFrames = 5
    var reacquireDistance = 0.15

    func track(_ frames: [CoverFrame]) -> [CoverCandidate] {
        guard let seed = acquire(frames) else {
            return frames.map { CoverCandidate(time: $0.time, presenter: nil, otherFaces: $0.faces.count) }
        }
        var last = seed
        var lastSeen = -Double.infinity
        var lost = false
        var history: [CGRect] = [seed]
        var pending: (box: CGRect, count: Int)?
        var result: [CoverCandidate] = []
        result.reserveCapacity(frames.count)

        for frame in frames {
            var match: Int?
            if !lost {
                match = bestMatch(for: last, in: frame.faces)
            } else if let index = reacquireCandidate(frame.faces, anchor: anchor(history)) {
                // Conservative: the same face, near the presenter's usual place, several frames running.
                let face = frame.faces[index].box
                if let previous = pending, sameFace(previous.box, face) {
                    pending = (face, previous.count + 1)
                } else {
                    pending = (face, 1)
                }
                if let confirmed = pending, confirmed.count >= confirmFrames {
                    lost = false
                    pending = nil
                    match = index
                }
            } else {
                pending = nil
            }

            if let index = match {
                let face = frame.faces[index]
                last = face.box
                lastSeen = frame.time
                history.append(face.box)
                if history.count > 300 { history.removeFirst(history.count - 300) }
                result.append(CoverCandidate(time: frame.time, presenter: face, otherFaces: frame.faces.count - 1))
            } else {
                if !lost, frame.time - lastSeen > tolerateMissing, lastSeen.isFinite { lost = true }
                result.append(CoverCandidate(time: frame.time, presenter: nil, otherFaces: frame.faces.count))
            }
        }
        return result
    }

    /// The presenter: over the first seconds with a face, the face nearest the middle of the
    /// picture (across), counted per frame; the face picked most often wins. Size doesn't count,
    /// so a guest leaning into the lens doesn't take over.
    func acquire(_ frames: [CoverFrame]) -> CGRect? {
        guard let start = frames.first(where: { !$0.faces.isEmpty })?.time else { return nil }
        var groups: [(box: CGRect, count: Int, firstTime: Double)] = []
        for frame in frames where frame.time <= start + acquireSeconds {
            guard let central = frame.faces.min(by: { centrality($0.box) < centrality($1.box) }) else { continue }
            if let index = groups.firstIndex(where: { sameFace($0.box, central.box) }) {
                groups[index].box = central.box
                groups[index].count += 1
            } else {
                groups.append((central.box, 1, frame.time))
            }
        }
        // The group seen most; the earliest wins a tie. Its first box is where tracking starts.
        guard let winner = groups.max(by: { $0.count == $1.count ? $0.firstTime > $1.firstTime : $0.count < $1.count })
        else { return nil }
        // Start from where that face was when the take began, so the first frames are tracked too.
        for frame in frames where frame.time <= start + acquireSeconds {
            if let face = frame.faces.first(where: { sameFace($0.box, winner.box) || overlaps($0.box, winner.box) }) {
                return face.box
            }
        }
        return winner.box
    }

    /// Distance from the vertical centre line (and a little from eye level), 0 is dead centre.
    private func centrality(_ box: CGRect) -> Double {
        Double(abs(box.midX - 0.5) + 0.25 * abs(box.midY - 0.6))
    }

    private func bestMatch(for last: CGRect, in faces: [CoverFace]) -> Int? {
        var best: (index: Int, score: Double)?
        for (index, face) in faces.enumerated() where sameFace(last, face.box) {
            let score = Self.iou(last, face.box) - shift(last, face.box)
            if best == nil || score > best!.score { best = (index, score) }
        }
        return best?.index
    }

    private func reacquireCandidate(_ faces: [CoverFace], anchor: (center: CGPoint, width: Double)) -> Int? {
        var best: (index: Int, distance: Double)?
        for (index, face) in faces.enumerated() {
            let distance = Double(hypot(face.box.midX - anchor.center.x, face.box.midY - anchor.center.y))
            let ratio = Double(face.box.width) / anchor.width
            guard distance <= reacquireDistance, sizeRange.contains(ratio) else { continue }
            if best == nil || distance < best!.distance { best = (index, distance) }
        }
        return best?.index
    }

    /// The presenter's usual place and size: the median of the boxes tracked so far.
    private func anchor(_ boxes: [CGRect]) -> (center: CGPoint, width: Double) {
        func median(_ values: [CGFloat]) -> CGFloat { values.sorted()[values.count / 2] }
        let center = CGPoint(x: median(boxes.map(\.midX)), y: median(boxes.map(\.midY)))
        return (center, Double(median(boxes.map(\.width))))
    }

    private func shift(_ a: CGRect, _ b: CGRect) -> Double {
        Double(hypot(a.midX - b.midX, a.midY - b.midY) / max(a.width, 0.001))
    }

    func sameFace(_ a: CGRect, _ b: CGRect) -> Bool {
        let ratio = Double(b.width / max(a.width, 0.001))
        guard sizeRange.contains(ratio) else { return false }
        return Self.iou(a, b) >= minimumIoU || shift(a, b) <= maximumShift
    }

    private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { Self.iou(a, b) >= minimumIoU }

    static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let overlap = a.intersection(b)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return 0 }
        let shared = overlap.width * overlap.height
        return Double(shared / (a.width * a.height + b.width * b.height - shared))
    }
}

// MARK: - Ranking

/// Scores the presenter's frames and picks the cover. Pure and deterministic.
struct CoverRanker {
    struct Pick: Equatable {
        var time: Double
        var score: Double
        /// Every rule passed, or a fallback had to relax some.
        var relaxed: Bool
        var why: String
    }

    enum Outcome: Equatable {
        case pick(Pick)
        case none(reason: String)
    }

    /// Never a frame this close to the end of the take (or of the part that's kept).
    var endMargin = 1.5
    /// An eye counts as open above this share of the presenter's usual openness in the take...
    var relativeEyeOpen = 0.75
    /// ...and above this ratio at all, whatever the usual is.
    var minimumEyeOpen = 0.12
    /// Turned or tilted more than this (radians, about 25 and 20 degrees) is facing away.
    var maximumYaw = 0.44
    var maximumRoll = 0.35
    /// Head tipped down more than this past the presenter's own level (radians, about 6
    /// degrees) is looking down at notes or a guest, not into the lens. Level is the
    /// presenter's 10th percentile: most takes are read to the lens, and the camera's height
    /// changes the number, so it's judged against the take itself.
    var maximumPitchDown = 0.1
    var maximumPitchUp = 0.3
    /// Mid-word: the mouth open wider than this (inner lips, height over width), or wider than
    /// most of the presenter's own frames, whichever allows more.
    var mouthOpenLimit = 0.15

    /// `window` is the part of the take that's kept (the finished file's trim), in take time;
    /// nil is the whole take.
    /// `excluding` are parts Clean Up cut out of the finished file (take time).
    func pick(_ candidates: [CoverCandidate], duration: Double, window: ClosedRange<Double>? = nil,
              excluding: [ClosedRange<Double>] = []) -> Outcome {
        let end = min(duration, window?.upperBound ?? duration) - endMargin
        let start = window?.lowerBound ?? 0
        let inRange = candidates.filter { candidate in
            candidate.time >= start && candidate.time <= end && !excluding.contains { $0.contains(candidate.time) }
        }
        let seen = inRange.compactMap { candidate in candidate.presenter.map { (candidate.time, $0) } }
        guard !seen.isEmpty else {
            return .none(reason: candidates.contains { $0.presenter != nil }
                ? "The presenter's face was only seen in the last \(Self.seconds(endMargin)) of the take."
                : "No face of the presenter was found in the take.")
        }
        // The presenter's own usual eye openness: glasses, eye shape and the camera angle all
        // change the ratio, so a blink is judged against this person, not a fixed number.
        let usualLeft = Self.upperMedian(seen.compactMap { $0.1.leftEye })
        let usualRight = Self.upperMedian(seen.compactMap { $0.1.rightEye })
        let level = Self.quantile(seen.map { $0.1.pitch }, 0.1) ?? 0
        let usualSmile = Self.quantile(seen.map { $0.1.smile }, 0.5) ?? 0
        let closedMouth = Self.quantile(seen.map { $0.1.mouthOpen }, 0.1) ?? 0
        let mouthLimit = max(mouthOpenLimit, Self.quantile(seen.map { $0.1.mouthOpen }, 0.4) ?? 0)

        func eyesOpen(_ face: CoverFace) -> Bool {
            guard let left = face.leftEye, let right = face.rightEye else { return false }
            return left >= max(minimumEyeOpen, relativeEyeOpen * (usualLeft ?? left))
                && right >= max(minimumEyeOpen, relativeEyeOpen * (usualRight ?? right))
        }
        func facing(_ face: CoverFace) -> Bool {
            abs(face.yaw) <= maximumYaw && abs(face.roll) <= maximumRoll
                && face.pitch - level <= maximumPitchDown && level - face.pitch <= maximumPitchUp
        }

        // Capture quality is the main signal; the rest nudge it.
        func score(_ face: CoverFace) -> Double {
            // Beards, lips and the head's tilt all shift the measure, so a smile is more lift than usual.
            let smileBonus = min(max(face.smile - usualSmile, 0), 0.05) * 2  // up to +0.1
            let mouthPenalty = max(0, face.mouthOpen - closedMouth) * 0.5    // speaking costs a little
            let posePenalty = abs(face.yaw) * 0.2 + abs(face.roll) * 0.1 + abs(face.pitch - level) * 0.5
            // Eyes wider than usual look awake and at the lens; narrower, tired or looking down.
            let open = [(face.leftEye, usualLeft), (face.rightEye, usualRight)].compactMap { eye, usual -> Double? in
                guard let eye, let usual, usual > 0 else { return nil }
                return min(eye / usual, 1.3)
            }
            let eyeBonus = open.isEmpty ? 0 : (open.reduce(0, +) / Double(open.count) - 1) * 0.2
            return face.quality + smileBonus + eyeBonus - mouthPenalty - posePenalty
        }

        func describe(_ face: CoverFace) -> String {
            var parts = ["face quality \(Self.format(face.quality))", "eyes open"]
            if face.smile - usualSmile > 0.03 { parts.append("smiling") }
            parts.append(face.mouthOpen <= closedMouth + 0.05 ? "mouth closed" : "mouth a little open")
            parts.append(facing(face) ? "facing the camera" : "turned or looking down a little")
            return parts.joined(separator: ", ") + "; score \(Self.format(score(face)))."
        }

        // Every rule.
        let strict = seen.filter { eyesOpen($0.1) && facing($0.1) && $0.1.mouthOpen <= mouthLimit }
        if let best = strict.max(by: { score($0.1) < score($1.1) }) {
            return .pick(Pick(time: best.0, score: Self.round(score(best.1)), relaxed: false, why: describe(best.1)))
        }
        // Nothing passed everything: eyes open still matters most, then the best of what's left.
        if let best = seen.filter({ eyesOpen($0.1) }).max(by: { score($0.1) < score($1.1) }) {
            return .pick(Pick(time: best.0, score: Self.round(score(best.1)), relaxed: true,
                              why: "No frame had the eyes open, the face to the camera and the mouth closed all at once, "
                                + "so this is the best frame with the eyes open: " + describe(best.1)))
        }
        return .none(reason: "The presenter's eyes weren't clearly open in any usable frame.")
    }

    /// The upper median (the 60th percentile), so a take full of blinks and looking down
    /// doesn't drag "usual" down with it.
    static func upperMedian(_ values: [Double]) -> Double? { quantile(values, 0.6) }

    static func quantile(_ values: [Double], _ q: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    static func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
    static func format(_ value: Double) -> String { String(format: "%.2f", value) }
    static func seconds(_ value: Double) -> String {
        value.rounded() == value ? "\(Int(value)) s" : String(format: "%.1f s", value)
    }
}

// MARK: - Landmark measurements

enum CoverLandmarks {
    /// Height over width of an outline of points (an eye, the inner lips).
    static func openness(_ points: [CGPoint]) -> Double? {
        guard points.count >= 4,
              let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(), maxX - minX > 0 else { return nil }
        return Double((maxY - minY) / (maxX - minX))
    }

    /// The mouth corners (leftmost and rightmost outer-lip points) against the lips' centre line
    /// (the mean height of the outline), over the mouth's width. Points with y up.
    static func smile(_ outerLips: [CGPoint]) -> Double {
        guard outerLips.count >= 6,
              let left = outerLips.min(by: { $0.x < $1.x }), let right = outerLips.max(by: { $0.x < $1.x }),
              right.x - left.x > 0 else { return 0 }
        let centre = outerLips.map(\.y).reduce(0, +) / CGFloat(outerLips.count)
        return Double(((left.y + right.y) / 2 - centre) / (right.x - left.x))
    }
}

// MARK: - Reading the take (Vision)

/// Which file the cover comes from: the ISO camera (ungraded, no graphics) when the take has
/// one, then the clean copy, then the program recording.
enum CoverSource: String, Codable, Equatable {
    case isoCamera, clean, program

    var label: String {
        switch self {
        case .isoCamera: "ISO camera"
        case .clean: "clean copy"
        case .program: "program recording"
        }
    }

    /// The take's files by StageView's naming: "<name>.mov", "<name> ISO Camera.mov", "<name> (clean).mov".
    static func choose(for program: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) })
        -> (source: CoverSource, file: URL) {
        let folder = program.deletingLastPathComponent()
        let name = program.deletingPathExtension().lastPathComponent
        let iso = folder.appendingPathComponent("\(name) ISO Camera.mov")
        if exists(iso) { return (.isoCamera, iso) }
        let clean = folder.appendingPathComponent("\(name) (clean).mov")
        if exists(clean) { return (.clean, clean) }
        return (.program, program)
    }
}

enum CoverAnalyzer {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Reads `movie` at about `fps` frames a second, `scoringWidth` pixels wide, and measures every
    /// face. Decoding is sequential (no seeking), which is far cheaper than asking for frames one by one.
    static func frames(of movie: URL, fps: Double = 10, scoringWidth: Int = 960,
                       range: ClosedRange<Double>? = nil) async throws -> (frames: [CoverFrame], duration: Double) {
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration).seconds
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure("\(movie.lastPathComponent) has no picture.")
        }
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let upright = natural.applying(transform)
        let width = max(64, min(scoringWidth, Int(abs(upright.width))))
        let height = Int((Double(width) * abs(upright.height) / max(abs(upright.width), 1)).rounded() / 2) * 2
        let scaledWidth = abs(natural.width) == abs(upright.width) ? width : height
        let scaledHeight = abs(natural.width) == abs(upright.width) ? height : width

        let reader = try AVAssetReader(asset: asset)
        if let range {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: range.lowerBound, preferredTimescale: 600),
                                           end: CMTime(seconds: range.upperBound, preferredTimescale: 600))
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: scaledWidth,
            kCVPixelBufferHeightKey as String: scaledHeight,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Couldn't read \(movie.lastPathComponent).") }

        let orientation = Self.orientation(transform)
        let step = 1 / fps
        var next = -Double.infinity
        var frames: [CoverFrame] = []
        while let sample = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            // Every third frame at 30 fps; a little slack so frame times that land just short still count.
            guard time.isFinite, time >= next - step * 0.2, let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            next = time + step
            let faces = autoreleasepool { measure(buffer, orientation: orientation) }
            frames.append(CoverFrame(time: time, faces: faces))
        }
        if reader.status == .failed { throw reader.error ?? Failure("Couldn't read \(movie.lastPathComponent).") }
        return (frames, duration)
    }

    /// Every face in one frame: landmarks (eyes, lips, yaw, roll), then capture quality.
    static func measure(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> [CoverFace] {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
        // The rectangles request gives a smooth yaw, roll and pitch; the landmarks request
        // reuses its faces rather than finding them again.
        let rectangles = VNDetectFaceRectanglesRequest()
        guard (try? handler.perform([rectangles])) != nil, let found = rectangles.results, !found.isEmpty else { return [] }
        let landmarks = VNDetectFaceLandmarksRequest()
        landmarks.inputFaceObservations = found
        let quality = VNDetectFaceCaptureQualityRequest()
        quality.inputFaceObservations = found
        try? handler.perform([landmarks, quality])
        let marked = landmarks.results ?? []
        let faces = marked.count == found.count ? marked : found
        let qualities = quality.results ?? []
        let rotated = orientation == .right || orientation == .left
        let size = CGSize(width: rotated ? CVPixelBufferGetHeight(buffer) : CVPixelBufferGetWidth(buffer),
                          height: rotated ? CVPixelBufferGetWidth(buffer) : CVPixelBufferGetHeight(buffer))
        return faces.enumerated().map { index, face in
            // The quality results come back in the order the faces went in.
            let score = qualities.count == faces.count ? qualities[index].faceCaptureQuality : nil
            var measured = CoverFace(box: face.boundingBox, quality: Double(score ?? 0),
                                     yaw: (found[index].yaw ?? face.yaw)?.doubleValue ?? 0,
                                     roll: (found[index].roll ?? face.roll)?.doubleValue ?? 0)
            if #available(macOS 12, *) { measured.pitch = (found[index].pitch ?? face.pitch)?.doubleValue ?? 0 }
            if let marks = face.landmarks {
                // In image pixels, so a face's box not being square doesn't skew the ratios.
                func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] { region?.pointsInImage(imageSize: size) ?? [] }
                measured.leftEye = CoverLandmarks.openness(points(marks.leftEye))
                measured.rightEye = CoverLandmarks.openness(points(marks.rightEye))
                measured.smile = CoverLandmarks.smile(points(marks.outerLips))
                measured.mouthOpen = CoverLandmarks.openness(points(marks.innerLips)) ?? 0
            }
            return measured
        }
    }

    private static func orientation(_ transform: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (transform.a, transform.b, transform.c, transform.d) {
        case (0, 1, -1, 0): .right
        case (0, -1, 1, 0): .left
        case (-1, 0, 0, -1): .down
        default: .up
        }
    }
}

// MARK: - The cover file

enum TakeCover {
    struct Result: Equatable {
        /// Nil when no frame was good enough; `note` says why.
        var file: URL?
        var time: Double?
        var score: Double?
        var source: CoverSource
        var sourceFile: URL
        var note: String
        /// Seconds spent, for the log.
        var elapsed: Double
    }

    /// "<title>.mp4" → "<title> (Cover).jpg", next to it (like "<title> (Vertical).mp4").
    static func coverURL(forFinished finished: URL) -> URL {
        finished.deletingLastPathComponent()
            .appendingPathComponent("\(finished.deletingPathExtension().lastPathComponent) (Cover).jpg")
    }

    /// Picks and writes the cover for a take. `window` is the part kept by Finishing (take time).
    /// Reads the take's files only; writes `output` alone.
    static func make(take program: URL, to output: URL, window: ClosedRange<Double>? = nil,
                     excluding: [ClosedRange<Double>] = []) async throws -> Result {
        let started = Date()
        let (source, file) = CoverSource.choose(for: program)
        let read = try await CoverAnalyzer.frames(of: file, range: window)
        let candidates = CoverTracker().track(read.frames)
        let outcome = CoverRanker().pick(candidates, duration: read.duration, window: window, excluding: excluding)
        let fromNote = source == .program
            ? "The take has no ISO camera file or clean copy, so the cover comes from the program recording."
            : "From the \(source.label) (no look or graphics)."
        switch outcome {
        case .none(let reason):
            try? FileManager.default.removeItem(at: output)
            return Result(file: nil, time: nil, score: nil, source: source, sourceFile: file,
                          note: "No cover: \(reason) \(fromNote)", elapsed: Date().timeIntervalSince(started))
        case .pick(let pick):
            try await writeStill(from: file, at: pick.time, to: output)
            return Result(file: output, time: pick.time, score: pick.score, source: source, sourceFile: file,
                          note: "\(pick.why) \(fromNote)", elapsed: Date().timeIntervalSince(started))
        }
    }

    /// The frame at exactly `time`, full size, as an sRGB JPEG at quality 0.9.
    static func writeStill(from movie: URL, at time: Double, to output: URL) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600_000))
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let data = CIContext().jpegRepresentation(
                of: CIImage(cgImage: image), colorSpace: srgb,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.9])
        else { throw CoverAnalyzer.Failure("Couldn't make the cover image.") }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
    }
}
