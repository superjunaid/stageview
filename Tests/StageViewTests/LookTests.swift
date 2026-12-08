import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI
import XCTest
@testable import StageView

// MARK: - Test frames

enum TestFrames {
    /// A BGRA buffer filled by `color(x, y)` (RGB, 0-255), top-left origin.
    static func buffer(width: Int, height: Int, tagged: Bool = true,
                       _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                         kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        let pixels = buffer!
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = color(x, y)
                let p = base + y * rowBytes + x * 4
                p[0] = b; p[1] = g; p[2] = r; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        // Tagged Rec. 709 like the camera's own frames, so colour round-trips like it does live.
        guard tagged else { return pixels }
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return pixels
    }

    /// Every pixel's bytes, row by row (padding left out).
    static func bytes(_ buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8]()
        out.reserveCapacity(width * height * 4)
        for y in 0..<height { out.append(contentsOf: UnsafeBufferPointer(start: base + y * rowBytes, count: width * 4)) }
        return out
    }

    /// (r, g, b) at x, y (top-left origin).
    static func pixel(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let p = base + y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        return (Int(p[2]), Int(p[1]), Int(p[0]))
    }

    /// A green screen with a skin-toned "person" (an ellipse with a darker shirt) in the middle.
    static func greenScreen(width: Int = 640, height: Int = 360) -> CVPixelBuffer {
        buffer(width: width, height: height) { x, y in
            let dx = Double(x - width / 2) / Double(width) * 4, dy = Double(y - height / 2) / Double(height) * 2.4
            guard dx * dx + dy * dy < 1 else { return (40, 170, 70) }
            return y > height * 6 / 10 ? (40, 60, 120) : (214, 160, 130)
        }
    }

    /// The person mask that goes with `greenScreen`: white inside the ellipse (Core Image, bottom-left origin).
    static func personMask(width: Int = 640, height: Int = 360) -> CIImage {
        let mask = buffer(width: width, height: height) { x, y in
            let dx = Double(x - width / 2) / Double(width) * 4, dy = Double(y - height / 2) / Double(height) * 2.4
            return dx * dx + dy * dy < 1 ? (255, 255, 255) : (0, 0, 0)
        }
        return CIImage(cvPixelBuffer: mask)
    }

    /// A skin-tone and colour chart: skin patches across the top, colour and grey patches below.
    static func chart(width: Int = 640, height: Int = 360) -> CVPixelBuffer {
        let skin: [(UInt8, UInt8, UInt8)] = [(255, 224, 196), (234, 192, 160), (214, 160, 130), (180, 122, 92),
                                              (141, 85, 60), (96, 58, 40)]
        let colors: [(UInt8, UInt8, UInt8)] = [(200, 40, 40), (220, 130, 30), (230, 210, 40), (60, 170, 60),
                                                (40, 150, 200), (50, 60, 180), (150, 60, 170), (200, 80, 140)]
        let greys: [(UInt8, UInt8, UInt8)] = (0..<8).map { let v = UInt8(16 + $0 * 32); return (v, v, v) }
        return buffer(width: width, height: height) { x, y in
            switch y * 3 / height {
            case 0: return skin[x * skin.count / width]
            case 1: return colors[x * colors.count / width]
            default: return greys[x * greys.count / width]
            }
        }
    }

    /// A lower third: an opaque white bar with a red block, transparent above (bottom-left origin).
    static func lowerThird(width: Int = 640, height: Int = 360) -> CIImage {
        let bar = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 20, width: width, height: 60))
        let block = CIImage(color: CIColor(red: 0.8, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 20, y: 30, width: 80, height: 40))
        return block.composited(over: bar).composited(over: CIImage(color: .clear))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
}

// MARK: - Processing order and bypass (PQ-01)

final class LookProcessingTests: XCTestCase {
    private let broadcast = LookPreset.broadcast.settings!
    private let strong = LookSettings(exposure: 0.4, contrast: 0.2, saturation: 0.4, warmth: 0.6, tint: 0.3, sharpness: 0.8)

    private func compositor(look: LookSettings?, background: Bool = false, graphics: Bool = false) -> ProgramCompositor {
        let compositor = ProgramCompositor()
        if let look { compositor.look.set(look, animated: false) }
        if background {
            compositor.backgroundReplacer.enabled = true
            compositor.backgroundReplacer.personOverride = TestFrames.personMask()
            compositor.backgroundReplacer.setBackground(image: CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.9))
                .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)), video: nil)
        }
        if graphics { compositor.setGraphics(TestFrames.lowerThird()) }
        return compositor
    }

    /// A long frame duration so graphics fade straight in.
    private func render(_ compositor: ProgramCompositor, _ camera: CVPixelBuffer) -> ProgramFrame {
        compositor.renderFrame(camera, frameDuration: 1)
    }

    func testNeutralLookAppliesNoFilter() {
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        XCTAssertTrue(LookProcessor.apply(image, .neutral) === image)
        XCTAssertTrue(LookProcessor.apply(image, LookSettings(contrast: 0.0001)) === image, "slider noise counts as neutral")
        XCTAssertFalse(LookProcessor.apply(image, broadcast) === image)
    }

    func testNeutralLookIsByteIdenticalToBypass() {
        let camera = TestFrames.chart()
        // Without graphics or a background, both give back the camera buffer itself.
        XCTAssertTrue(render(compositor(look: nil), camera).program === camera)
        let zeroed = compositor(look: strong)
        zeroed.look.set(.neutral, animated: false)
        XCTAssertTrue(render(zeroed, camera).program === camera)
        XCTAssertFalse(render(zeroed, camera).lookActive)

        // With graphics and a background, the rendered frames match byte for byte.
        for background in [false, true] {
            let off = render(compositor(look: nil, background: background, graphics: true), camera).program
            let neutral = compositor(look: strong, background: background, graphics: true)
            neutral.look.set(.neutral, animated: false)
            let on = render(neutral, camera).program
            XCTAssertEqual(TestFrames.bytes(off), TestFrames.bytes(on), "background: \(background)")
        }
    }

    /// No colour or range shift through the program: with graphics on (so the frame is rendered)
    /// and the look off, the camera's pixels come out as they went in.
    func testProgramKeepsCameraColours() {
        let tagged = TestFrames.chart()
        let untagged = TestFrames.buffer(width: 640, height: 360, tagged: false) { x, y in
            let p = TestFrames.pixel(tagged, x, y)
            return (UInt8(p.0), UInt8(p.1), UInt8(p.2))
        }
        for camera in [tagged, untagged] {
            let program = render(compositor(look: nil, graphics: true), camera).program
            XCTAssertFalse(program === camera)
            for (x, y) in [(10, 10), (330, 10), (630, 10), (10, 150), (330, 150), (630, 150), (20, 250), (200, 250)] {
                let a = TestFrames.pixel(camera, x, y), b = TestFrames.pixel(program, x, y)
                XCTAssertLessThanOrEqual(max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)), 1, "at \(x),\(y): \(a) vs \(b)")
            }
        }
    }

    func testKeyMaskIsBuiltFromTheUntouchedCamera() {
        let camera = TestFrames.greenScreen()
        let withLook = compositor(look: strong, background: true)
        let withoutLook = compositor(look: nil, background: true)
        _ = render(withLook, camera)
        _ = render(withoutLook, camera)
        let context = CIContext()
        func maskBytes(_ c: ProgramCompositor, _ buffer: CVPixelBuffer) -> [UInt8] {
            let mask = c.backgroundReplacer.layers(buffer)!.mask
            var out = [UInt8](repeating: 0, count: 640 * 360 * 4)
            context.render(mask, toBitmap: &out, rowBytes: 640 * 4, bounds: CGRect(x: 0, y: 0, width: 640, height: 360),
                           format: .RGBA8, colorSpace: nil)
            return out
        }
        let maskOn = maskBytes(withLook, camera), maskOff = maskBytes(withoutLook, camera)
        XCTAssertEqual(maskOn, maskOff, "the key and person mask are the same with the look on and off")
        XCTAssertTrue(maskOn.contains(0) && maskOn.contains(255), "the mask keys something out and keeps something")

        // And the person's own pixels are graded, so the look really was on.
        let on = render(withLook, camera).program, off = render(withoutLook, camera).program
        XCTAssertFalse(TestFrames.pixel(on, 320, 150) == TestFrames.pixel(off, 320, 150))
    }

    func testBackgroundPixelsAreNotGraded() {
        let camera = TestFrames.greenScreen()
        let on = render(compositor(look: strong, background: true), camera).program
        let off = render(compositor(look: nil, background: true), camera).program
        // Corners and sides: the replacement background, identical.
        for (x, y) in [(5, 5), (634, 5), (5, 354), (634, 354), (40, 180), (600, 180)] {
            XCTAssertTrue(TestFrames.pixel(on, x, y) == TestFrames.pixel(off, x, y), "background at \(x),\(y)")
        }
        // The person's face: graded.
        XCTAssertFalse(TestFrames.pixel(on, 320, 150) == TestFrames.pixel(off, 320, 150), "the person gets the look")
    }

    func testLowerThirdPixelsAreNotGraded() {
        let camera = TestFrames.chart()
        for background in [false, true] {
            let on = render(compositor(look: strong, background: background, graphics: true), camera).program
            let off = render(compositor(look: nil, background: background, graphics: true), camera).program
            // The lower third sits at y 20-80 from the bottom: rows 280-340 from the top.
            for (x, y) in [(50, 310), (300, 300), (600, 330), (30, 285)] {
                XCTAssertTrue(TestFrames.pixel(on, x, y) == TestFrames.pixel(off, x, y), "graphics at \(x),\(y)")
            }
            XCTAssertTrue(TestFrames.pixel(on, 300, 300) == (255, 255, 255))
            // The camera above it: graded.
            XCTAssertFalse(TestFrames.pixel(on, 400, 60) == TestFrames.pixel(off, 400, 60))
        }
    }

    func testCleanAndISOFilesGetTheUntouchedCamera() {
        let camera = TestFrames.chart()
        let frame = render(compositor(look: broadcast, graphics: true), camera)
        XCTAssertTrue(frame.clean === camera)
        XCTAssertFalse(frame.program === camera)
        XCTAssertTrue(Recorder.videoFrame(for: .clean, program: frame.program, clean: frame.clean) === camera)
        XCTAssertTrue(Recorder.videoFrame(for: .isoCamera, program: frame.program, clean: frame.clean) === camera)
        XCTAssertTrue(Recorder.videoFrame(for: .program, program: frame.program, clean: frame.clean) === frame.program)
        XCTAssertNotEqual(TestFrames.bytes(frame.program), TestFrames.bytes(camera))
        // Even without graphics, where the look alone makes the program differ from the camera.
        let lookOnly = render(compositor(look: broadcast), camera)
        XCTAssertTrue(lookOnly.clean === camera)
        XCTAssertFalse(lookOnly.program === camera)
    }

    func testBeforeIsPreviewOnly() {
        let camera = TestFrames.chart()
        let normal = render(compositor(look: strong, graphics: true), camera)
        let holding = compositor(look: strong, graphics: true)
        holding.look.showBefore = true
        let before = render(holding, camera)
        XCTAssertNil(normal.preview)
        // The recording gets the same program either way.
        XCTAssertEqual(TestFrames.bytes(before.program), TestFrames.bytes(normal.program))
        // The operator's preview gets the picture without the look.
        let bypass = render(compositor(look: nil, graphics: true), camera).program
        XCTAssertEqual(TestFrames.bytes(before.preview!), TestFrames.bytes(bypass))
        // With the look off there's nothing to compare, so no extra picture.
        let off = compositor(look: nil)
        off.look.showBefore = true
        XCTAssertNil(render(off, camera).preview)
    }

    func testLookCostIsSampled() {
        let camera = TestFrames.chart()
        let c = compositor(look: broadcast)
        let costs = (0..<(ProgramCompositor.costSampleInterval * 2)).compactMap { _ in render(c, camera).lookCost }
        XCTAssertEqual(costs.count, 2, "measured about once a second at 30 fps")
        XCTAssertTrue(costs.allSatisfy { $0 >= 0 })
    }

    func testWarmthAndTintDirections() {
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
        let context = CIContext()
        func rgb(_ look: LookSettings) -> (Int, Int, Int) {
            var px = [UInt8](repeating: 0, count: 4)
            context.render(LookProcessor.apply(grey, look), toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 4, y: 4, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return (Int(px[0]), Int(px[1]), Int(px[2]))
        }
        let warm = rgb(LookSettings(warmth: 0.5)), cool = rgb(LookSettings(warmth: -0.5))
        XCTAssertGreaterThan(warm.0, warm.2, "warmer is redder than blue")
        XCTAssertLessThan(cool.0, cool.2, "cooler is bluer")
        let magenta = rgb(LookSettings(tint: 0.8)), green = rgb(LookSettings(tint: -0.8))
        XCTAssertLessThan(magenta.1, magenta.0, "positive tint is magenta (less green)")
        XCTAssertGreaterThan(green.1, green.0, "negative tint is green")
        let brighter = rgb(LookSettings(exposure: 0.5))
        XCTAssertGreaterThan(brighter.1, rgb(.neutral).1)
    }

    func testPresetSwitchFadesWithoutSkippingFrames() {
        let processor = LookProcessor()
        let natural = LookPreset.natural.settings!, vibrant = LookPreset.vibrant.settings!
        processor.set(natural, animated: false)
        XCTAssertEqual(processor.next(frameDuration: 1.0 / 30).look, natural)
        processor.set(vibrant, animated: true)
        var looks: [LookSettings] = []
        for _ in 0..<12 { looks.append(processor.next(frameDuration: 1.0 / 30).look) }
        // Every frame gets a look, moving steadily from Natural to Vibrant, arriving within 0.3 s.
        XCTAssertGreaterThan(looks[0].saturation, natural.saturation)
        XCTAssertLessThan(looks[0].saturation, vibrant.saturation)
        XCTAssertEqual(zip(looks, looks.dropFirst()).filter { $0.saturation > $1.saturation }.count, 0)
        XCTAssertEqual(looks[9], vibrant)
        XCTAssertEqual(looks[11], vibrant)
        // A slider move applies on the very next frame.
        processor.set(LookSettings(saturation: 0.1), animated: false)
        XCTAssertEqual(processor.next(frameDuration: 1.0 / 30).look, LookSettings(saturation: 0.1))
    }

    /// The measured cost at 1080p: with the look minus without, for the PR and the < 8 ms target.
    func testLookCostAt1080p() throws {
        let camera = TestFrames.buffer(width: 1920, height: 1080) { x, y in
            (UInt8((x * 255) / 1920), UInt8((y * 255) / 1080), UInt8(((x + y) * 255) / 3000))
        }
        func average(_ c: ProgramCompositor, _ frames: Int = 60) -> Double {
            for _ in 0..<10 { _ = c.renderFrame(camera, frameDuration: 1.0 / 30) }  // warm up
            let started = CACurrentMediaTime()
            for _ in 0..<frames { _ = c.renderFrame(camera, frameDuration: 1.0 / 30) }
            return (CACurrentMediaTime() - started) / Double(frames) * 1000
        }
        let graphicsOff = average(compositor(look: nil, graphics: true))
        let graphicsBroadcast = average(compositor(look: broadcast, graphics: true))
        let plainBroadcast = average(compositor(look: broadcast))
        let plainVibrant = average(compositor(look: LookPreset.vibrant.settings!))
        let plainStrong = average(compositor(look: strong))
        print(String(format: "LOOK COST 1080p: graphics only %.2f ms, graphics+Broadcast %.2f ms (adds %.2f); "
                     + "look alone (camera otherwise passed through): Broadcast %.2f ms, Vibrant %.2f ms, every slider %.2f ms",
                     graphicsOff, graphicsBroadcast, graphicsBroadcast - graphicsOff, plainBroadcast, plainVibrant, plainStrong))
        // Timing limits hold on real Macs; CI runners have a slow virtual GPU, so there the costs are only printed.
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "timing limits are checked on real Macs, not CI")
        XCTAssertLessThan(graphicsBroadcast - graphicsOff, 8)
        XCTAssertLessThan(plainStrong, 8)
    }
}

// MARK: - Presets, saving and migration (PQ-02)

final class LookPresetTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "look-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testPresetsAreConservative() {
        for preset in LookPreset.allCases where preset != .custom {
            let s = preset.settings!
            XCTAssertEqual(s, s.clamped(), preset.label)
            XCTAssertLessThanOrEqual(abs(s.exposure), 0.2, preset.label)
            XCTAssertLessThanOrEqual(abs(s.contrast), 0.1, preset.label)
            XCTAssertLessThanOrEqual(abs(s.saturation), 0.3, preset.label)
            XCTAssertLessThanOrEqual(abs(s.warmth), 0.35, preset.label)
            XCTAssertLessThanOrEqual(abs(s.tint), 0.1, preset.label)
            XCTAssertLessThanOrEqual(s.sharpness, 0.4, preset.label)
            XCTAssertFalse(s.isNeutral, preset.label)
        }
        XCTAssertNil(LookPreset.custom.settings)
        XCTAssertEqual(LookPreset.matching(LookPreset.broadcast.settings!), .broadcast)
        XCTAssertEqual(LookPreset.matching(LookSettings(contrast: 0.2)), .custom)
    }

    func testPresetNames() {
        XCTAssertEqual(LookPreset.named("broadcast"), .broadcast)
        XCTAssertEqual(LookPreset.named("Warm Studio"), .warmStudio)
        XCTAssertEqual(LookPreset.named("warm-studio"), .warmStudio)
        XCTAssertEqual(LookPreset.named("VIBRANT"), .vibrant)
        XCTAssertNil(LookPreset.named("custom"))
        XCTAssertNil(LookPreset.named("sepia"))
    }

    func testDefaultIsOff() {
        let look = CameraLook.default
        XCTAssertFalse(look.enabled)
        XCTAssertEqual(look.preset, .natural)
        XCTAssertTrue(look.effective.isNeutral)
        XCTAssertTrue(CameraLookStore(defaults: defaults()).look(for: "cam").effective.isNeutral)
    }

    func testRoundTrip() throws {
        let look = CameraLook(enabled: true, preset: .custom, settings: LookSettings(exposure: 0.3, saturation: -0.2, sharpness: 0.5))
        let decoded = try JSONDecoder().decode(CameraLook.self, from: JSONEncoder().encode(look))
        XCTAssertEqual(decoded, look)
    }

    func testMigrationFromPartialAndUnknownSaves() throws {
        func decode(_ json: String) throws -> CameraLook {
            try JSONDecoder().decode(CameraLook.self, from: Data(json.utf8))
        }
        // Nothing saved but the switch: Natural.
        let empty = try decode(#"{"enabled": true}"#)
        XCTAssertEqual(empty.preset, .natural)
        XCTAssertEqual(empty.settings, LookPreset.natural.settings)
        XCTAssertEqual(empty.version, CameraLook.currentVersion)
        // A preset name only: its values.
        XCTAssertEqual(try decode(#"{"preset": "warmStudio"}"#).settings, LookPreset.warmStudio.settings)
        // A preset from a newer version: its values kept, as Custom.
        let future = try decode(#"{"version": 9, "enabled": true, "preset": "cinematic", "settings": {"contrast": 0.1, "glow": 1}}"#)
        XCTAssertEqual(future.preset, .custom)
        XCTAssertEqual(future.settings, LookSettings(contrast: 0.1))
        XCTAssertEqual(future.version, CameraLook.currentVersion)
        // Hand-edited values past the safe ranges are clamped.
        let wild = try decode(#"{"preset": "custom", "settings": {"exposure": 5, "sharpness": 3, "saturation": -9}}"#)
        XCTAssertEqual(wild.settings, LookSettings(exposure: 1, saturation: -0.5, sharpness: 1))
    }

    func testPerCameraWithGlobalFallback() {
        let store = CameraLookStore(defaults: defaults())
        let broadcast = CameraLook(enabled: true, preset: .broadcast)
        store.setLook(broadcast, for: "canon-r8")
        XCTAssertEqual(store.look(for: "canon-r8"), broadcast)
        XCTAssertTrue(store.hasOwnLook("canon-r8"))
        // A camera without its own look starts from the last one saved; so does the test video.
        XCTAssertEqual(store.look(for: "facetime"), broadcast)
        XCTAssertFalse(store.hasOwnLook("facetime"))
        XCTAssertEqual(store.look(for: nil), broadcast)
        let warm = CameraLook(enabled: true, preset: .warmStudio)
        store.setLook(warm, for: "facetime")
        XCTAssertEqual(store.look(for: "canon-r8"), broadcast, "each camera keeps its own")
        XCTAssertEqual(store.look(for: "facetime"), warm)
        XCTAssertEqual(store.look(for: "capture-card"), warm)
        // Survives a relaunch (a new store on the same defaults).
        XCTAssertEqual(CameraLookStore(defaults: store.defaults).look(for: "canon-r8"), broadcast)
    }

    func testPictureLookEditsAndSwitchesCameras() {
        let store = CameraLookStore(defaults: defaults())
        let processor = LookProcessor()
        let look = PictureLook(processor: processor, store: store, cameraID: "canon-r8")
        XCTAssertFalse(look.enabled)
        XCTAssertTrue(processor.next(frameDuration: 1).look.isNeutral, "off: the program gets no look")

        look.enabled = true
        look.choose(.broadcast)
        XCTAssertEqual(processor.next(frameDuration: 1).look, LookPreset.broadcast.settings)
        look.set(\.warmth, 0.2)
        XCTAssertEqual(look.preset, .custom, "moving a slider makes it Custom")
        XCTAssertEqual(processor.next(frameDuration: 1.0 / 30).look.warmth, 0.2, accuracy: 0.0001, "sliders apply at once")
        look.set(\.sharpness, 9)
        XCTAssertEqual(look.settings.sharpness, 1, "clamped")
        look.resetToNatural()
        XCTAssertEqual(look.preset, .natural)
        XCTAssertEqual(look.settings, LookPreset.natural.settings)
        look.choose(.vibrant)

        // Another camera: starts from the global (last) look; editing it leaves the R8's alone.
        look.select(cameraID: "facetime")
        XCTAssertEqual(look.preset, .vibrant)
        look.enabled = false
        XCTAssertTrue(processor.next(frameDuration: 1).look.isNeutral)
        look.select(cameraID: "canon-r8")
        XCTAssertTrue(look.enabled)
        XCTAssertEqual(look.preset, .vibrant)
        XCTAssertEqual(processor.next(frameDuration: 1).look, LookPreset.vibrant.settings)

        // Before is never saved and only flips the processor's preview switch.
        look.showingBefore = true
        XCTAssertTrue(processor.showBefore)
        XCTAssertEqual(PictureLook(processor: LookProcessor(), store: store, cameraID: "canon-r8").showingBefore, false)
    }
}

// MARK: - Sample frames (only when STAGEVIEW_LOOK_SAMPLES is set to a folder)

final class LookSampleTests: XCTestCase {
    @MainActor
    func testWriteSamples() throws {
        guard let folder = ProcessInfo.processInfo.environment["STAGEVIEW_LOOK_SAMPLES"] else {
            throw XCTSkip("Set STAGEVIEW_LOOK_SAMPLES to a folder to write before/after sample frames.")
        }
        let out = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let context = CIContext()
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let camera = TestFrames.chart(width: 960, height: 540)
        let original = CIImage(cvPixelBuffer: camera)
        func write(_ image: CIImage, _ name: String) throws {
            try context.writePNGRepresentation(of: image, to: out.appendingPathComponent(name), format: .RGBA8, colorSpace: sRGB)
        }
        for preset in LookPreset.allCases where preset != .custom {
            let compositor = ProgramCompositor()
            compositor.look.set(preset.settings!, animated: false)
            let after = CIImage(cvPixelBuffer: compositor.render(camera, frameDuration: 1))
            // Before on the left, after on the right, with a 12-pixel gap.
            let pair = after.transformed(by: CGAffineTransform(translationX: 972, y: 0)).composited(over: original)
                .composited(over: CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)))
                .cropped(to: CGRect(x: 0, y: 0, width: 1932, height: 540))
            try write(pair, "look-\(preset.rawValue)-before-after.png")
        }
        // The green screen: the look on the person only, the background and lower third untouched.
        let green = TestFrames.greenScreen()
        for (name, look) in [("off", LookSettings.neutral), ("vibrant", LookPreset.vibrant.settings!)] {
            let compositor = ProgramCompositor()
            compositor.look.set(look, animated: false)
            compositor.backgroundReplacer.enabled = true
            compositor.backgroundReplacer.personOverride = TestFrames.personMask()
            compositor.backgroundReplacer.setBackground(image: CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.9))
                .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360)), video: nil)
            compositor.setGraphics(TestFrames.lowerThird())
            try write(CIImage(cvPixelBuffer: compositor.render(green, frameDuration: 1)), "greenscreen-look-\(name).png")
        }

        // The Settings → Camera → Picture Quality section, rendered offscreen.
        let defaults = UserDefaults(suiteName: "look-samples-\(UUID().uuidString)")!
        let look = PictureLook(processor: LookProcessor(), store: CameraLookStore(defaults: defaults), cameraID: "sample")
        look.choose(LookChoice.preset(.broadcast))
        let renderer = ImageRenderer(content: PictureQualityControls(look: look, signal: CameraSignalInfo())
            .padding(16).frame(width: 440)
            .background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        if let image = renderer.cgImage {
            try write(CIImage(cgImage: image), "panel.png")
        }
    }
}
