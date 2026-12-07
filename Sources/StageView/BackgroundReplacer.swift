import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
import Vision
import simd

/// Puts the live background behind the person on camera, filling the whole frame, for a green
/// screen that doesn't cover the whole picture (a small round one behind the chair).
///
/// What's kept is decided in two steps. First a chroma key: StageView samples the screen's actual
/// colour around the person about once a second, and keys out pixels whose colour is close to it,
/// comparing colour relative to brightness so shadowed parts of the screen go too. Something with
/// only a tint of the screen's colour (grey hair with spill, a black mic reflecting the screen)
/// is far from it and stays; the tint is then taken out (despill) so edges aren't green. Then, since the room around a small screen isn't green, the Mac's
/// person detection marks the person: what's kept is what isn't green and is either right by
/// the person, or a dark object (a mic, a stand) well inside the green screen area. Everything
/// else, including the room in the corners, becomes the background.
///
/// The region work runs on a 480-pixel-wide copy; the key itself is cut at full resolution so
/// hair stays sharp. Runs on the capture queue.
final class BackgroundReplacer: @unchecked Sendable {
    private let lock = NSLock()
    private var _enabled = false
    private var still: CIImage?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var lastVideoFrame: CIImage?

    private var notGreen: CIFilter
    private var isGreen: CIFilter
    private var despill: CIFilter
    private let dark: CIFilter
    /// The screen's colour, sampled from the frame, as chroma for its brightness (Cb, Cr ÷ Y).
    private var key = SIMD2<Float>(-0.35, -0.45)
    private var _strength: Float = 0.35
    private let sampler = CIContext(options: [.cacheIntermediates: false])
    private let sequence = VNSequenceRequestHandler()
    private let request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    private var person: CIImage?
    private var frame = 0
    /// Person detection runs every frame, or every second or third when the Mac is busy.
    private var stride = 1

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }

    /// How close to the screen's colour something must be to go: 0.2 (only the screen itself)
    /// to 0.7 (also colours near it). Like the similarity setting of other keyers.
    var strength: Float {
        get { lock.withLock { _strength } }
        set { lock.withLock { _strength = newValue; keyChanged = true } }
    }
    private var keyChanged = false

    /// Tests: a fixed person mask instead of Vision's.
    var personOverride: CIImage? {
        get { lock.withLock { _personOverride } }
        set { lock.withLock { _personOverride = newValue } }
    }
    private var _personOverride: CIImage?

    init() {
        (notGreen, isGreen, despill) = Self.keyCubes(key: SIMD2(-0.35, -0.45), strength: 0.35)
        dark = Self.cube { r, g, b in
            let luma = 0.3 * r + 0.59 * g + 0.11 * b
            let k = 1 - min(max((luma - 0.22) / 0.12, 0), 1)
            return (k, k, k, 1)
        }
    }

    /// Colour as chroma for its brightness: (Cb, Cr) ÷ Y (BT.709), and Y.
    static func chroma(_ r: Float, _ g: Float, _ b: Float) -> (c: SIMD2<Float>, y: Float) {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let cb = (b - y) / 1.8556, cr = (r - y) / 1.5748
        return (SIMD2(cb, cr) / max(y, 0.1), y)
    }

    /// How much of a colour to keep (1) or key out (0): its distance from the screen's colour,
    /// against the strength of the screen's colour.
    private static func keep(_ c: SIMD2<Float>, key: SIMD2<Float>, strength: Float) -> Float {
        let size = max(simd_length(key), 0.05)
        let distance = simd_length(c - key)
        let similarity = strength * size, blend = 0.25 * size
        return min(max((distance - similarity) / blend, 0), 1)
    }

    static func keyCubes(key: SIMD2<Float>, strength: Float) -> (CIFilter, CIFilter, CIFilter) {
        let notGreen = cube { r, g, b in let k = keep(chroma(r, g, b).c, key: key, strength: strength); return (k, k, k, 1) }
        let isGreen = cube { r, g, b in let k = 1 - keep(chroma(r, g, b).c, key: key, strength: strength); return (k, k, k, 1) }
        // Despill: take away the part of each colour that points towards the screen's colour.
        let direction = key / max(simd_length(key), 0.0001)
        let despill = cube { r, g, b in
            let (c, y) = chroma(r, g, b)
            let along = simd_dot(c, direction)
            guard along > 0 else { return (r, g, b, 1) }
            let cleaned = (c - direction * along) * max(y, 0.1)
            let red = y + 1.5748 * cleaned.y, blue = y + 1.8556 * cleaned.x
            let green = (y - 0.2126 * red - 0.0722 * blue) / 0.7152
            return (min(max(red, 0), 1), min(max(green, 0), 1), min(max(blue, 0), 1), 1)
        }
        return (notGreen, isGreen, despill)
    }

    /// Measures the screen's colour from the area around the person, and rebuilds the key if it moved.
    private func sampleKeyColour(small: CIImage, person: CIImage) {
        let width = 96, height = 54
        let extent = small.extent
        let tinyFrame = small.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height))
        let tinyPerson = person.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / person.extent.width,
                                                                  y: CGFloat(height) / person.extent.height))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var mask = [UInt8](repeating: 0, count: width * height * 4)
        sampler.render(tinyFrame, toBitmap: &pixels, rowBytes: width * 4, bounds: tinyFrame.extent, format: .RGBA8,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        sampler.render(tinyPerson, toBitmap: &mask, rowBytes: width * 4, bounds: tinyPerson.extent, format: .RGBA8, colorSpace: nil)
        var cbs: [Float] = [], crs: [Float] = []
        for i in 0..<(width * height) where mask[i * 4] < 40 {
            let r = Float(pixels[i * 4]) / 255, g = Float(pixels[i * 4 + 1]) / 255, b = Float(pixels[i * 4 + 2]) / 255
            // Clearly green to teal, not too dark: the screen, not the room.
            guard g > r * 1.15, g > b * 0.9, max(r, g, b) > 0.08 else { continue }
            let c = Self.chroma(r, g, b).c
            cbs.append(c.x)
            crs.append(c.y)
        }
        // Not enough screen in view to be sure: keep the last key.
        let changed = lock.withLock { () -> Bool in let changed = keyChanged; keyChanged = false; return changed }
        if cbs.count >= 40 {
            cbs.sort()
            crs.sort()
            let sampled = SIMD2(cbs[cbs.count / 2], crs[crs.count / 2])
            guard changed || simd_length(sampled - key) > 0.03 else { return }
            key = sampled
        } else if !changed {
            return
        }
        (notGreen, isGreen, despill) = Self.keyCubes(key: key, strength: strength)
    }

    /// What goes behind the person: a picture, a playing video, or nothing (camera as it is).
    func setBackground(image: CIImage?, video: AVPlayerItemVideoOutput?) {
        lock.withLock {
            still = image
            videoOutput = video
            lastVideoFrame = nil
        }
    }

    /// The pieces of a replaced-background frame, kept apart so the software look can go on the
    /// person (the foreground) only: the mask is built from the untouched camera buffer, and the
    /// background goes behind ungraded.
    struct Layers {
        /// The camera with the screen's tint taken out of the edges (despill), full frame.
        let foreground: CIImage
        /// The background, filled to the frame.
        let background: CIImage
        /// 1 where the camera is kept, 0 where the background shows.
        let mask: CIImage

        /// The foreground (or a graded copy of it) over the background, through the mask.
        func composited(foreground graded: CIImage? = nil) -> CIImage {
            (graded ?? foreground).applyingFilter("CIBlendWithMask", parameters: [
                "inputBackgroundImage": background, "inputMaskImage": mask,
            ])
        }
    }

    /// The camera frame with the background replaced, or nil when it's off or there's no background.
    func process(_ buffer: CVPixelBuffer) -> CIImage? {
        layers(buffer)?.composited()
    }

    /// The layers for this frame, or nil when replacement is off or there's no background.
    func layers(_ buffer: CVPixelBuffer) -> Layers? {
        guard let background = currentBackground() else { return nil }
        if let personOverride = lock.withLock({ _personOverride }) {
            frame += 1
            return layers(buffer, person: personOverride, background: background)
        }

        // Person detection, reused for a frame or two when it's running slow.
        if person == nil || frame % stride == 0 {
            let started = CACurrentMediaTime()
            if (try? sequence.perform([request], on: buffer)) != nil, let mask = request.results?.first?.pixelBuffer {
                person = CIImage(cvPixelBuffer: mask)
            }
            let took = CACurrentMediaTime() - started
            stride = took > 0.04 ? 3 : took > 0.02 ? 2 : 1
        }
        frame += 1
        guard let person else { return nil }
        return layers(buffer, person: person, background: background)
    }

    /// The key and region work for one frame, given the person mask (from Vision, or a test).
    func layers(_ buffer: CVPixelBuffer, person: CIImage, background: CIImage) -> Layers {
        let camera = CIImage(cvPixelBuffer: buffer)
        let extent = camera.extent, width = extent.width

        // Where to keep things, worked out small.
        let smallWidth: CGFloat = 480
        let scale = smallWidth / width
        let small = camera.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let smallExtent = small.extent
        let personSmall = person.transformed(by: CGAffineTransform(scaleX: smallExtent.width / person.extent.width,
                                                                   y: smallExtent.height / person.extent.height))
        if frame % 30 == 1 { sampleKeyColour(small: small, person: personSmall) }
        let personGrown = personSmall.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": smallWidth * 0.008]).cropped(to: smallExtent)
        let green = apply(isGreen, to: small).cropped(to: smallExtent)
        let union = green.applyingFilter("CIMaximumCompositing", parameters: ["inputBackgroundImage": personGrown])
        let close = smallWidth * 0.06
        // The green screen and the person, with gaps closed so a mic in front of the screen is inside.
        // Clamped first, so the edge of the frame doesn't eat into them (a mic at the bottom edge).
        let studio = union.cropped(to: smallExtent).clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": close])
            .applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": close]).cropped(to: smallExtent)
        let inner = studio.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": smallWidth * 0.03]).cropped(to: smallExtent)
        let darkInside = apply(dark, to: small).cropped(to: smallExtent)
            .applyingFilter("CIMultiplyCompositing", parameters: ["inputBackgroundImage": inner])
        let region = personGrown.applyingFilter("CIMaximumCompositing", parameters: ["inputBackgroundImage": darkInside])
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            .applyingGaussianBlur(sigma: 2).cropped(to: extent)
        // Well inside the person, everything is kept whatever its colour: the key only decides at
        // the edges, so dark hair with green spill can't turn see-through.
        let core = personSmall.clampedToExtent()
            .applyingFilter("CIMorphologyMinimum", parameters: ["inputRadius": smallWidth * 0.015])
            .applyingGaussianBlur(sigma: 2).cropped(to: smallExtent)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)).cropped(to: extent)

        // The key at full size, limited to that region, with the person's core always kept.
        let mask = apply(notGreen, to: camera).cropped(to: extent)
            .applyingFilter("CIMultiplyCompositing", parameters: ["inputBackgroundImage": region])
            .applyingFilter("CIMaximumCompositing", parameters: ["inputBackgroundImage": core])
            .applyingGaussianBlur(sigma: width * 0.0015).cropped(to: extent)
        return Layers(foreground: apply(despill, to: camera).cropped(to: extent),
                      background: Self.fill(background, to: extent), mask: mask)
    }

    private func currentBackground() -> CIImage? {
        lock.withLock {
            guard _enabled else { return nil }
            if let videoOutput {
                let time = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
                if videoOutput.hasNewPixelBuffer(forItemTime: time),
                   let pixels = videoOutput.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                    lastVideoFrame = CIImage(cvPixelBuffer: pixels)
                }
                return lastVideoFrame
            }
            return still
        }
    }

    private func apply(_ filter: CIFilter, to image: CIImage) -> CIImage {
        filter.setValue(image, forKey: kCIInputImageKey)
        return filter.outputImage ?? image
    }

    /// Scaled to cover the frame and centred, like Fill.
    private static func fill(_ image: CIImage, to extent: CGRect) -> CIImage {
        let scale = max(extent.width / image.extent.width, extent.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(
            translationX: extent.midX - scaled.extent.midX, y: extent.midY - scaled.extent.midY)).cropped(to: extent)
    }

    private static func cube(_ value: (Float, Float, Float) -> (Float, Float, Float, Float)) -> CIFilter {
        let size = 64
        var data = [Float]()
        data.reserveCapacity(size * size * size * 4)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let v = value(Float(r) / Float(size - 1), Float(g) / Float(size - 1), Float(b) / Float(size - 1))
            data += [v.0, v.1, v.2, v.3]
        }}}
        // Applied to sRGB values (what the thresholds are written for), not Core Image's linear light.
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.cubeDimension = Float(size)
        filter.cubeData = data.withUnsafeBufferPointer { Data(buffer: $0) }
        filter.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        return filter
    }
}
