import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// One camera frame's outputs. `program` goes to the program views and the program file;
/// `preview` (only while the operator holds "Before") goes to the operator's preview instead;
/// `clean` is the untouched camera buffer, for the clean and ISO files.
struct ProgramFrame {
    let program: CVPixelBuffer
    let preview: CVPixelBuffer?
    let clean: CVPixelBuffer
    /// Whether the software look changed this frame.
    let lookActive: Bool
    /// Measured extra time the look took on this frame (sampled about once a second), seconds.
    let lookCost: Double?
    /// Time spent on the extra render without the look (Before, or the cost sample), seconds.
    /// Not part of the program's own processing, so the Signal panel leaves it out.
    var comparisonTime: Double = 0
    /// Whether web overlays were on this frame.
    var overlaysActive = false
    /// Measured extra time the web overlays took on this frame (sampled about once a second), seconds.
    var overlayCost: Double?
}

/// Combines the camera with on-camera graphics (lower thirds, titles) into the program feed:
/// what the preview, the prompter and the recording all show. Runs on the capture queue.
///
/// Order: the green-screen key and person mask come from the untouched camera buffer; the
/// software look goes on the camera only; then the replacement background (ungraded); then
/// graphics (ungraded), with web overlays below or above the lower third (each overlay says which).
final class ProgramCompositor: @unchecked Sendable {
    private let lock = NSLock()
    private var graphics: CIImage?
    private var opacity: CGFloat = 0
    private var targetOpacity: CGFloat = 0
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var framesSinceCostSample = 0
    /// How often the look's cost is measured (one extra render without it), in frames.
    static let costSampleInterval = 30
    /// Green screen: the live background behind the person, when switched on.
    let backgroundReplacer = BackgroundReplacer()
    /// The software look on the camera picture (Picture Quality).
    let look = LookProcessor()
    /// Web overlays (VOCA captions and other browser sources): their latest frames.
    let webOverlays = WebOverlayLayers()
    private var framesSinceOverlaySample = 0

    /// Graphics drawn at any size (they're stretched to the camera frame); nil fades them out.
    func setGraphics(_ image: CIImage?) {
        lock.withLock {
            if let image {
                graphics = image
                targetOpacity = 1
            } else {
                targetOpacity = 0
            }
        }
    }

    /// Returns the camera frame with graphics on top, or the camera frame itself when there are none.
    func render(_ camera: CVPixelBuffer, frameDuration: Double) -> CVPixelBuffer {
        renderFrame(camera, frameDuration: frameDuration).program
    }

    /// The program for this camera frame, plus the operator's "before" picture when asked for.
    func renderFrame(_ camera: CVPixelBuffer, frameDuration: Double) -> ProgramFrame {
        let (overlay, alpha) = lock.withLock { () -> (CIImage?, CGFloat) in
            let step = CGFloat(frameDuration / 0.3)  // 0.3 s fades
            opacity = targetOpacity > opacity ? min(targetOpacity, opacity + step) : max(targetOpacity, opacity - step)
            if opacity == 0 && targetOpacity == 0 { graphics = nil }
            return (graphics, opacity)
        }
        let (settings, showBefore) = look.next(frameDuration: frameDuration)
        let layers = backgroundReplacer.layers(camera)
        let graphicsLayer = alpha > 0 ? overlay : nil
        // The newest frame of each web overlay: never waits for a page.
        let web = webOverlays.current()
        let size = CGSize(width: CVPixelBufferGetWidth(camera), height: CVPixelBufferGetHeight(camera))
        if webOverlays.programSize != size { webOverlays.programSize = size }

        let started = CACurrentMediaTime()
        let program = renderImage(Self.compose(camera: camera, layers: layers, look: settings,
                                               overlay: graphicsLayer, alpha: alpha, web: web), like: camera)
        let renderTime = CACurrentMediaTime() - started
        var frame = ProgramFrame(program: program, preview: nil, clean: camera, lookActive: !settings.isNeutral, lookCost: nil)
        frame.overlaysActive = !web.isEmpty

        // About once a second (half a second apart from the look's sample), the same frame
        // without the web overlays, to measure what they add.
        framesSinceOverlaySample += 1
        if !web.isEmpty, framesSinceOverlaySample >= Self.costSampleInterval {
            framesSinceOverlaySample = 0
            let bypassStarted = CACurrentMediaTime()
            _ = renderImage(Self.compose(camera: camera, layers: layers, look: settings, overlay: graphicsLayer, alpha: alpha),
                            like: camera)
            let without = CACurrentMediaTime() - bypassStarted
            frame.overlayCost = max(0, renderTime - without)
            frame.comparisonTime += without
        } else if web.isEmpty {
            framesSinceOverlaySample = Self.costSampleInterval / 2
        }

        guard !settings.isNeutral else { return frame }
        // The same frame without the look: for the operator's Before, and about once a second to
        // measure what the look adds (with minus without).
        framesSinceCostSample += 1
        let sample = framesSinceCostSample >= Self.costSampleInterval
        if sample { framesSinceCostSample = 0 }
        guard showBefore || sample else { return frame }
        let bypassStarted = CACurrentMediaTime()
        let before = renderImage(Self.compose(camera: camera, layers: layers, look: .neutral,
                                              overlay: graphicsLayer, alpha: alpha, web: web), like: camera)
        let without = CACurrentMediaTime() - bypassStarted
        var result = ProgramFrame(program: program, preview: showBefore ? before : nil, clean: camera, lookActive: true,
                                  lookCost: sample ? max(0, renderTime - without) : nil,
                                  comparisonTime: frame.comparisonTime + without)
        result.overlaysActive = frame.overlaysActive
        result.overlayCost = frame.overlayCost
        return result
    }

    /// The program picture for a frame, or nil when it's the camera frame unchanged (no
    /// background, no look, no graphics, no web overlays).
    static func compose(camera: CVPixelBuffer, layers: BackgroundReplacer.Layers?, look: LookSettings,
                        overlay: CIImage?, alpha: CGFloat, web: [WebOverlayFrame] = []) -> CIImage? {
        let showsGraphics = overlay != nil && alpha > 0
        guard layers != nil || !look.isNeutral || showsGraphics || !web.isEmpty else { return nil }
        var image: CIImage
        if let layers {
            // The look on the person only; the background stays as chosen.
            image = layers.composited(foreground: LookProcessor.apply(layers.foreground, look))
        } else {
            image = LookProcessor.apply(CIImage(cvPixelBuffer: camera), look)
        }
        for layer in web where layer.order == .belowLowerThird {
            image = place(layer.image, over: image, alpha: layer.opacity)
        }
        if let overlay, alpha > 0 {
            image = place(overlay, over: image, alpha: alpha)
        }
        for layer in web where layer.order == .aboveLowerThird {
            image = place(layer.image, over: image, alpha: layer.opacity)
        }
        return image
    }

    /// `layer` stretched to `base`'s size and laid over it at `alpha`.
    private static func place(_ layer: CIImage, over base: CIImage, alpha: CGFloat) -> CIImage {
        let extent = base.extent
        guard layer.extent.width > 0, layer.extent.height > 0 else { return base }
        var layer = layer.transformed(by: CGAffineTransform(translationX: -layer.extent.minX, y: -layer.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: extent.width / layer.extent.width,
                                               y: extent.height / layer.extent.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        if alpha < 1 {
            layer = layer.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)])
        }
        return layer.composited(over: base)
    }

    /// Renders `image` into a pooled buffer, or returns the camera frame itself when there's
    /// nothing to render. The output is encoded in the same colour space Core Image read the
    /// camera frame in (Rec. 709 from the camera's own tags) and carries the camera's tags, so
    /// untouched pixels come out as they went in: no gamma or range shift when graphics, a
    /// background or the look switch on.
    private func renderImage(_ image: CIImage?, like camera: CVPixelBuffer) -> CVPixelBuffer {
        guard let image else { return camera }
        let extent = image.extent
        guard let output = makeBuffer(width: Int(extent.width), height: Int(extent.height)) else { return camera }
        context.render(image, to: output, bounds: extent, colorSpace: Self.colorSpace(of: camera))
        CVBufferPropagateAttachments(camera, output)
        return output
    }

    /// The colour space Core Image reads `buffer` in: from its colour tags, else sRGB (what Core
    /// Image assumes for untagged frames).
    static func colorSpace(of buffer: CVPixelBuffer) -> CGColorSpace {
        CIImage(cvPixelBuffer: buffer).colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let size = CGSize(width: width, height: height)
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}

/// Sends program frames to every program view on screen (main window, camera window, prompter).
/// Operator previews (the main window's camera and the camera window) can be handed a different
/// picture, the software look's "before", while everything else, the recording included, keeps
/// getting the program.
final class ProgramDisplay: @unchecked Sendable {
    private struct Target {
        let layer: AVSampleBufferDisplayLayer
        let operatorPreview: Bool
    }

    private let lock = NSLock()
    private var targets: [Target] = []

    func add(_ layer: AVSampleBufferDisplayLayer, operatorPreview: Bool = false) {
        lock.withLock {
            targets.removeAll { $0.layer === layer }
            targets.append(Target(layer: layer, operatorPreview: operatorPreview))
        }
    }

    func remove(_ layer: AVSampleBufferDisplayLayer) {
        lock.withLock { targets.removeAll { $0.layer === layer } }
    }

    /// Shows `buffer` everywhere, or `preview` instead on operator previews when given.
    func show(_ buffer: CVPixelBuffer, preview: CVPixelBuffer? = nil, at time: CMTime) {
        let targets = lock.withLock { self.targets }
        guard !targets.isEmpty, let sample = Self.sampleBuffer(buffer, at: time) else { return }
        let previewSample = preview.flatMap { Self.sampleBuffer($0, at: time) }
        for target in targets {
            let renderer = target.layer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            renderer.enqueue(target.operatorPreview ? previewSample ?? sample : sample)
        }
    }

    /// Clears the views, e.g. when the camera stops.
    func clear() {
        for target in lock.withLock({ targets }) {
            target.layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    static func sampleBuffer(_ buffer: CVPixelBuffer, at time: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// Shows the program feed. Mirroring is for self-view only (the prompter); the operator
/// sees the program the right way round, the way it's recorded.
struct ProgramView: NSViewRepresentable {
    let display: ProgramDisplay
    var mirrored = false
    /// The operator's own preview: shows the software look's "before" while it's held.
    /// Presenter-facing views (the prompter) always show the program.
    var operatorPreview = false

    func makeNSView(context: Context) -> ProgramNSView { ProgramNSView(display: display, operatorPreview: operatorPreview) }

    func updateNSView(_ view: ProgramNSView, context: Context) {
        view.mirrored = mirrored
    }
}

final class ProgramNSView: NSView {
    private let display: ProgramDisplay
    private let operatorPreview: Bool
    private let videoLayer = AVSampleBufferDisplayLayer()

    var mirrored = false {
        didSet { if mirrored != oldValue { needsLayout = true } }
    }

    init(display: ProgramDisplay, operatorPreview: Bool = false) {
        self.display = display
        self.operatorPreview = operatorPreview
        super.init(frame: .zero)
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
        videoLayer.videoGravity = .resizeAspect
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.bounds = bounds
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        videoLayer.setAffineTransform(mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { display.remove(videoLayer) } else { display.add(videoLayer, operatorPreview: operatorPreview) }
    }
}

/// Writes the program (and optionally the clean camera) with the microphone to movie files.
/// Every call happens on the capture queue.
final class Recorder: @unchecked Sendable {
    enum Kind { case program, clean, isoCamera, isoAudio }

    /// The picture each file gets: the program file the program (graphics and software look);
    /// the clean copy and the ISO camera the untouched camera buffer.
    static func videoFrame(for kind: Kind, program: CVPixelBuffer, clean: CVPixelBuffer) -> CVPixelBuffer {
        kind == .program ? program : clean
    }

    private struct Output {
        let kind: Kind
        let writer: AVAssetWriter
        let video: AVAssetWriterInput?
        let adaptor: AVAssetWriterInputPixelBufferAdaptor?
        let audio: AVAssetWriterInput?
    }

    let programURL: URL
    let cleanURL: URL?
    /// ISO tracks: the camera alone (video only) and the microphone alone (WAV, every channel).
    let isoCameraURL: URL?
    let isoAudioURL: URL?
    private var outputs: [Output] = []
    private var startTime: CMTime?
    private var failed = false
    private var framesWaitingForAudio = 0
    /// Audio waiting for each output's writer to be ready, and where its sound track has got to.
    /// Compressed audio is written back to back whatever the timestamps say, so a buffer that's
    /// skipped (or never arrives) would pull everything after it earlier and the sound would
    /// drift ahead of the picture. Audio is queued instead of dropped, and any real gap is filled
    /// with exactly that much silence.
    private var audioQueues: [[CMSampleBuffer]] = []
    private var audioEnds: [CMTime?] = []
    /// Silence put in to keep the sound in sync, in seconds (program file).
    private(set) var silenceFilled = 0.0
    /// The sizes the files are written at, once recording has started.
    private(set) var sizes: RecordingSizes?
    /// Frames a writer wasn't ready for (it was still busy with earlier ones), and appends that failed.
    private(set) var skippedFrames = 0
    private(set) var failedAppends = 0

    /// Pauses, in the camera's clock. Every file gets the same offset from it.
    private(set) var timeline = PauseTimeline()
    /// Paused before the first frame was written: nothing starts until it's resumed.
    private var pausedBeforeStart = false
    /// Resume was asked for; the next camera frame is where recording picks up again.
    private var resumeRequested = false
    /// Audio that came in after the pause started, kept until the recording resumes, since the
    /// microphone can run ahead of the camera: the part from the resume point on goes in.
    private var heldAudio: [(sample: CMSampleBuffer, kinds: Set<Kind>, from: CMTime)] = []
    /// The last camera frame written and the one before it (camera clock), for the frame length.
    private var lastVideoTime = CMTime.invalid
    private var previousVideoTime = CMTime.invalid
    /// Where the audio taken so far ends (camera clock), so a pause never cuts into sound
    /// that's already on its way to the files.
    private var acceptedAudioEnd = CMTime.invalid
    /// The frame rate the camera was set to, for Continue This Take.
    let frameRate: Double?
    /// What the files are written as, once recording has started (for Continue This Take).
    private(set) var format: TakeJoin.Format?

    var files: TakeJoin.Files {
        TakeJoin.Files(program: programURL, clean: cleanURL, isoCamera: isoCameraURL,
                       isoAudio: outputs.contains { $0.kind == .isoAudio } || startTime == nil ? isoAudioURL : nil)
    }

    init(programURL: URL, cleanURL: URL?, isoCameraURL: URL? = nil, isoAudioURL: URL? = nil, frameRate: Double? = nil) {
        self.programURL = programURL
        self.cleanURL = cleanURL
        self.isoCameraURL = isoCameraURL
        self.isoAudioURL = isoAudioURL
        self.frameRate = frameRate
    }

    convenience init(files: TakeJoin.Files, frameRate: Double?) {
        self.init(programURL: files.program, cleanURL: files.clean, isoCameraURL: files.isoCamera,
                  isoAudioURL: files.isoAudio, frameRate: frameRate)
    }

    var isPaused: Bool { pausedBeforeStart || timeline.isPaused }

    /// Stops taking camera frames and sound until `resume()`. The pause starts after the last
    /// frame and the last sound already taken, so nothing written is cut short.
    func pause() {
        guard !isPaused, !failed else { return }
        guard startTime != nil, lastVideoTime.isNumeric else {
            pausedBeforeStart = true
            return
        }
        let frameLength = previousVideoTime.isNumeric && lastVideoTime > previousVideoTime
            ? lastVideoTime - previousVideoTime : CMTime(value: 1, timescale: 30)
        var point = lastVideoTime + frameLength
        if acceptedAudioEnd.isNumeric, acceptedAudioEnd > point { point = acceptedAudioEnd }
        timeline.pause(at: point)
        resumeRequested = false
    }

    /// Picks up again at the next camera frame, which goes straight after the last one written.
    func resume() {
        if pausedBeforeStart {
            pausedBeforeStart = false
        } else if timeline.isPaused {
            resumeRequested = true
        }
    }

    func appendVideo(program: CVPixelBuffer, clean: CVPixelBuffer, at time: CMTime, audioFormat: CMAudioFormatDescription?,
                     rawAudioFormat: CMAudioFormatDescription? = nil) {
        guard !failed, time.isNumeric, !pausedBeforeStart else { return }
        if let pausedAt = timeline.pausedAt, time >= pausedAt {
            // Paused: the camera keeps running for the previews, but this frame isn't recorded.
            guard resumeRequested else { return }
            resumeRequested = false
            timeline.resume(at: time)
            let held = heldAudio
            heldAudio = []
            for entry in held { take(entry.sample, for: entry.kinds, from: entry.from) }
        }
        if startTime == nil {
            // The sound track is set up from the microphone's format, so wait for the first audio
            // (it can lag the first frame when the camera starts with the recording). Without a
            // microphone, start picture-only after about 1.5 seconds.
            if audioFormat == nil, framesWaitingForAudio < 45 {
                framesWaitingForAudio += 1
                return
            }
            let width = CVPixelBufferGetWidth(program), height = CVPixelBufferGetHeight(program)
            do {
                // Each file is the size of the frames it gets: the program from the compositor, the
                // clean copy and ISO from the camera itself (the same size today, but each follows its own).
                let cleanWidth = CVPixelBufferGetWidth(clean), cleanHeight = CVPixelBufferGetHeight(clean)
                outputs = [try Self.makeOutput(kind: .program, url: programURL, width: width, height: height, audioFormat: audioFormat)]
                if let cleanURL {
                    outputs.append(try Self.makeOutput(kind: .clean, url: cleanURL, width: cleanWidth, height: cleanHeight,
                                                       audioFormat: audioFormat))
                }
                if let isoCameraURL {
                    outputs.append(try Self.makeOutput(kind: .isoCamera, url: isoCameraURL, width: cleanWidth,
                                                       height: cleanHeight, audioFormat: nil))
                }
                let cleanSize = CGSize(width: cleanWidth, height: cleanHeight)
                sizes = RecordingSizes(program: CGSize(width: width, height: height),
                                       clean: cleanURL == nil ? nil : cleanSize,
                                       isoCamera: isoCameraURL == nil ? nil : cleanSize)
                if let isoAudioURL, let rawAudioFormat {
                    outputs.append(try Self.makeISOAudio(url: isoAudioURL, format: rawAudioFormat))
                }
            } catch {
                NSLog("StageView: can't start recording: %@", error.localizedDescription)
                failed = true
                return
            }
            for output in outputs {
                if output.writer.startWriting() {
                    output.writer.startSession(atSourceTime: time)
                } else {
                    Self.log(output.writer)
                }
            }
            startTime = time
            audioQueues = Array(repeating: [], count: outputs.count)
            audioEnds = Array(repeating: nil, count: outputs.count)
            format = TakeJoin.Format(size: CGSize(width: width, height: height), frameRate: frameRate,
                                     audio: outputs[0].audio == nil ? nil : TakeJoin.AudioSpec(audioFormat),
                                     isoAudio: outputs.contains { $0.kind == .isoAudio } ? TakeJoin.AudioSpec(rawAudioFormat) : nil)
        }
        guard let offset = timeline.offset(at: time) else { return }
        let fileTime = time - offset
        previousVideoTime = lastVideoTime
        lastVideoTime = time
        drainAudio()
        // Appending to a writer that has failed raises an exception, so check first.
        for output in outputs where output.writer.status == .writing {
            guard let video = output.video, let adaptor = output.adaptor else { continue }
            guard video.isReadyForMoreMediaData else {
                skippedFrames += 1
                continue
            }
            if !adaptor.append(Self.videoFrame(for: output.kind, program: program, clean: clean), withPresentationTime: fileTime) {
                failedAppends += 1
                Self.log(output.writer)
            }
        }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard let startTime, time.isNumeric, time >= startTime else { return }
        queueAudio(sample, for: [.program, .clean])
    }

    /// The microphone as it came in, for the ISO audio file.
    func appendRawAudio(_ sample: CMSampleBuffer) {
        queueAudio(sample, for: [.isoAudio])
    }

    private func queueAudio(_ sample: CMSampleBuffer, for kinds: Set<Kind>) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        guard let startTime, time.isNumeric, time >= startTime else { return }
        if let pausedAt = timeline.pausedAt {
            let end = time + Self.duration(of: sample)
            // Sound from before the pause still goes in; the rest waits for the resume point.
            if time < pausedAt { take(sample, for: kinds, from: time) }
            if end > pausedAt {
                heldAudio.append((sample, kinds, max(time, pausedAt)))
                // A second is plenty: the microphone is never that far ahead of the camera.
                let keepFrom = end - CMTime(value: 1, timescale: 1)
                heldAudio.removeAll { CMSampleBufferGetPresentationTimeStamp($0.sample) + Self.duration(of: $0.sample) < keepFrom }
            }
            return
        }
        take(sample, for: kinds, from: time)
    }

    /// Queues the parts of `sample` from `from` on that aren't inside a pause, each moved
    /// earlier by the time paused before it.
    private func take(_ sample: CMSampleBuffer, for kinds: Set<Kind>, from: CMTime) {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let end = time + Self.duration(of: sample)
        for piece in timeline.pieces(start: max(time, from), end: end) {
            guard let slice = Self.slice(sample, from: piece.start, to: piece.end, movedEarlierBy: piece.offset) else { continue }
            for index in outputs.indices where outputs[index].audio != nil && kinds.contains(outputs[index].kind) {
                audioQueues[index].append(slice)
                // A writer that stays stuck for seconds: let the oldest go (the gap is filled with silence).
                if audioQueues[index].count > 600 { audioQueues[index].removeFirst() }
            }
            if !acceptedAudioEnd.isNumeric || piece.end > acceptedAudioEnd { acceptedAudioEnd = piece.end }
        }
        drainAudio()
    }

    /// The samples of a linear PCM buffer between two times (camera clock), retimed `offset`
    /// earlier. The buffer itself when it's all kept and not moved. Cuts fall on whole samples.
    static func slice(_ sample: CMSampleBuffer, from start: CMTime, to end: CMTime, movedEarlierBy offset: CMTime) -> CMSampleBuffer? {
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let count = CMSampleBufferGetNumSamples(sample)
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let rate = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mSampleRate, rate > 0, count > 0
        else { return offset == .zero && start <= time ? sample : nil }
        let first = min(max(Int(((start - time).seconds * rate).rounded()), 0), count)
        let last = min(max(Int(((end - time).seconds * rate).rounded()), first), count)
        guard last > first else { return nil }
        if first == 0, last == count, offset == .zero { return sample }
        var cut: CMSampleBuffer? = sample
        if first > 0 || last < count {
            cut = nil
            guard CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sample,
                                                         sampleRange: CFRange(location: first, length: last - first),
                                                         sampleBufferOut: &cut) == noErr else { return nil }
        }
        guard let cut else { return nil }
        let scale = CMTimeScale(rate)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: scale),
                                        presentationTimeStamp: time + CMTime(value: CMTimeValue(first), timescale: scale) - offset,
                                        decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: cut, sampleTimingEntryCount: 1,
                                                    sampleTimingArray: &timing, sampleBufferOut: &retimed) == noErr
        else { return nil }
        return retimed
    }

    private func drainAudio() {
        for index in outputs.indices {
            let output = outputs[index]
            guard let audio = output.audio, output.writer.status == .writing else { continue }
            while let sample = audioQueues[index].first, audio.isReadyForMoreMediaData {
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                let length = Self.duration(of: sample)
                if let end = audioEnds[index] {
                    let gap = (time - end).seconds
                    if time + length <= end {
                        // Already covered (a repeated buffer): skip it.
                        audioQueues[index].removeFirst()
                        continue
                    }
                    if gap > 0.005, let silence = Self.silence(like: sample, seconds: gap, at: end) {
                        guard audio.append(silence) else { Self.log(output.writer); break }
                        if index == 0 { silenceFilled += gap }
                        audioEnds[index] = time
                        guard audio.isReadyForMoreMediaData else { break }
                    }
                }
                guard audio.append(sample) else { Self.log(output.writer); break }
                audioQueues[index].removeFirst()
                audioEnds[index] = time + length
            }
        }
    }

    static func duration(of sample: CMSampleBuffer) -> CMTime {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let rate = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mSampleRate, rate > 0
        else { return CMSampleBufferGetDuration(sample) }
        return CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(sample)), timescale: CMTimeScale(rate))
    }

    /// Silence in the same format as `sample` (linear PCM), starting at `time`.
    private static func silence(like sample: CMSampleBuffer, seconds: Double, at time: CMTime) -> CMSampleBuffer? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBytesPerFrame > 0 else { return nil }
        let frames = Int((seconds * asbd.mSampleRate).rounded())
        guard frames > 0 else { return nil }
        let length = frames * Int(asbd.mBytesPerFrame)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) == noErr
        else { return nil }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                             sampleCount: frames, presentationTimeStamp: time,
                                                             packetDescriptions: nil, sampleBufferOut: &out)
        return out
    }

    private static func log(_ writer: AVAssetWriter) {
        NSLog("StageView: recording to %@ failed: %@", writer.outputURL.lastPathComponent,
              writer.error.map { "\($0)" } ?? "unknown error")
    }

    /// Finishes the files; `done` gets whether the program file was written.
    func finish(_ done: @escaping @Sendable (Bool) -> Void) {
        guard startTime != nil, !outputs.isEmpty else {
            outputs.forEach { $0.writer.cancelWriting() }
            done(false)
            return
        }
        // Write out the audio still waiting before closing the files.
        for _ in 0..<100 where audioQueues.contains(where: { !$0.isEmpty }) {
            drainAudio()
            if audioQueues.allSatisfy(\.isEmpty) { break }
            usleep(10_000)
        }
        if silenceFilled > 0.05 {
            NSLog("StageView: filled %.2f s of missing audio with silence to keep %@ in sync",
                  silenceFilled, programURL.lastPathComponent)
        }
        let group = DispatchGroup()
        for output in outputs where output.writer.status == .writing {
            output.video?.markAsFinished()
            output.audio?.markAsFinished()
            group.enter()
            output.writer.finishWriting { group.leave() }
        }
        let program = outputs[0].writer
        group.notify(queue: .main) { done(program.status == .completed) }
    }

    /// The ISO audio: every input channel as it came in, as 24-bit WAV.
    private static func makeISOAudio(url: URL, format: CMAudioFormatDescription) throws -> Output {
        let writer = try AVAssetWriter(outputURL: url, fileType: .wav)
        let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        let channels = max(Int(description?.mChannelsPerFrame ?? 2), 1)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono
            : channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: description?.mSampleRate ?? 48_000,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ], sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        return Output(kind: .isoAudio, writer: writer, video: nil, adaptor: nil, audio: input)
    }

    private static func makeOutput(kind: Kind, url: URL, width: Int, height: Int,
                                   audioFormat: CMAudioFormatDescription?) throws -> Output {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Written in 10-second fragments, so a crash or power cut loses at most the last few seconds.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: width * height * 8,  // ~16.6 Mbps at 1080p
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        writer.add(video)

        var audio: AVAssetWriterInput?
        if let audioFormat, let description = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee {
            let channels = min(Int(description.mChannelsPerFrame), 2)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: description.mSampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 128_000 * channels,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audio = input
            }
        }
        return Output(kind: kind, writer: writer, video: video, adaptor: adaptor, audio: audio)
    }
}
