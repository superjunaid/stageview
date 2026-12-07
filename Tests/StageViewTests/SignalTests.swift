import XCTest
@testable import StageView

final class FormatPickerTests: XCTestCase {
    private let v420 = FourCC.code("420v")
    private let yuvs = FourCC.code("yuvs")
    private let uyvy = FourCC.code("2vuy")
    private let mjpeg = FourCC.code("dmb1")

    private func format(_ width: Int, _ height: Int, _ pixel: UInt32, _ rates: Double...) -> CameraFormatOption {
        CameraFormatOption(width: width, height: height, pixelFormat: pixel,
                           frameRates: rates.map { FrameRateRange(min: $0, max: $0) })
    }

    /// Cam Link 4K class: 4K up to 30, 1080p up to 60, in several pixel formats.
    private var captureCard: [CameraFormatOption] {
        [format(3840, 2160, yuvs, 30, 25, 24), format(3840, 2160, v420, 30, 25, 24),
         format(1920, 1080, yuvs, 60, 50, 30), format(1920, 1080, v420, 60, 50, 30),
         format(1280, 720, v420, 60, 30)]
    }

    func testOneFormatCameraKeepsItsFormat() {
        // The Canon R8 over USB: 1920×1080 420v at 30 fps and nothing else.
        let r8 = [format(1920, 1080, v420, 30)]
        for target in FrameRateTarget.allCases {
            let choice = FormatPicker.best(r8, target: target.fps)
            XCTAssertEqual(choice?.width, 1920)
            XCTAssertEqual(choice?.height, 1080)
            XCTAssertEqual(choice?.pixelFormat, v420)
        }
        XCTAssertEqual(FormatPicker.best(r8, target: 30)?.fps, 30)
        XCTAssertEqual(FormatPicker.best(r8, target: 60)?.fps, 30, "can't go faster than the camera")
        let decision = FormatPicker.decide(options: r8, target: 30, override: nil,
                                           active: FormatChoice(r8[0], fps: 30), isRecording: false)
        XCTAssertFalse(decision.applyNow, "already running its only format: nothing to change")
        XCTAssertFalse(decision.pending)
    }

    func testAutomaticStopsAt1080p() {
        let choice = FormatPicker.best(captureCard, target: 30)
        XCTAssertEqual(choice, FormatChoice(width: 1920, height: 1080, pixelFormat: v420, fps: 30))
    }

    func testFourKOnlyCameraStillGetsFourK() {
        let options = [format(3840, 2160, v420, 30)]
        XCTAssertEqual(FormatPicker.best(options, target: 30)?.width, 3840)
    }

    func testFourKByOverride() {
        let override = FormatChoice(width: 3840, height: 2160, pixelFormat: v420, fps: 30)
        let decision = FormatPicker.decide(options: captureCard, target: 30, override: override,
                                           active: nil, isRecording: false)
        XCTAssertEqual(decision.choice, override)
    }

    func testTarget60Picks1080p60() {
        let choice = FormatPicker.best(captureCard, target: 60)
        XCTAssertEqual(choice, FormatChoice(width: 1920, height: 1080, pixelFormat: v420, fps: 60))
    }

    func testTarget25And24() {
        XCTAssertEqual(FormatPicker.best(captureCard, target: 25)?.fps, 25)
        XCTAssertEqual(FormatPicker.best(captureCard, target: 24)?.width, 3840)  // this card has no 1080p24, so the rate wins
    }

    func testPrefersCheapPixelFormats() {
        let options = [format(1920, 1080, mjpeg, 30), format(1920, 1080, uyvy, 30), format(1920, 1080, v420, 30)]
        XCTAssertEqual(FormatPicker.best(options, target: 30)?.pixelFormat, v420)
        let noBiplanar = [format(1920, 1080, mjpeg, 30), format(1920, 1080, uyvy, 30)]
        XCTAssertEqual(FormatPicker.best(noBiplanar, target: 30)?.pixelFormat, uyvy)
    }

    func testResolutionBeatsPixelFormat() {
        let options = [format(1280, 720, v420, 30), format(1920, 1080, yuvs, 30)]
        XCTAssertEqual(FormatPicker.best(options, target: 30)?.width, 1920)
    }

    func testNothingReachesTargetUsesFastest() {
        let options = [format(3840, 2160, v420, 15), format(1920, 1080, v420, 30)]
        let choice = FormatPicker.best(options, target: 60)
        XCTAssertEqual(choice?.width, 1920)
        XCTAssertEqual(choice?.fps, 30)
    }

    func testNTSCRatesCountAsTarget() {
        let options = [format(1920, 1080, v420, 29.97)]
        let choice = FormatPicker.best(options, target: 30)
        XCTAssertEqual(choice?.fps ?? 0, 29.97, accuracy: 0.001)
    }

    func testRangeRunsAtTarget() {
        let webcam = [CameraFormatOption(width: 1920, height: 1080, pixelFormat: v420,
                                         frameRates: [FrameRateRange(min: 1, max: 60)])]
        XCTAssertEqual(FormatPicker.best(webcam, target: 30)?.fps, 30)
        XCTAssertEqual(FormatPicker.best(webcam, target: 24)?.fps, 24)
    }

    func testOverrideHonored() {
        let override = FormatChoice(width: 1280, height: 720, pixelFormat: v420, fps: 60)
        let decision = FormatPicker.decide(options: captureCard, target: 30, override: override,
                                           active: nil, isRecording: false)
        XCTAssertEqual(decision.choice, override)
        XCTAssertTrue(decision.applyNow)
        XCTAssertFalse(decision.overrideUnavailable)
    }

    func testOverrideNotOfferedFallsBackToBest() {
        let override = FormatChoice(width: 1280, height: 720, pixelFormat: v420, fps: 120)
        let decision = FormatPicker.decide(options: captureCard, target: 30, override: override,
                                           active: nil, isRecording: false)
        XCTAssertEqual(decision.choice?.width, 1920)
        XCTAssertTrue(decision.overrideUnavailable)
    }

    func testNeverChangesWhileRecording() {
        let active = FormatChoice(width: 1920, height: 1080, pixelFormat: v420, fps: 30)
        let override = FormatChoice(width: 3840, height: 2160, pixelFormat: v420, fps: 30)
        let recording = FormatPicker.decide(options: captureCard, target: 30, override: override,
                                            active: active, isRecording: true)
        XCTAssertFalse(recording.applyNow)
        XCTAssertTrue(recording.pending)
        XCTAssertEqual(recording.choice, override)
        let stopped = FormatPicker.decide(options: captureCard, target: 30, override: override,
                                          active: active, isRecording: false)
        XCTAssertTrue(stopped.applyNow)
        XCTAssertFalse(stopped.pending)
        // Back to what's running while still recording: nothing waits.
        let reverted = FormatPicker.decide(options: captureCard, target: 30, override: active,
                                           active: active, isRecording: true)
        XCTAssertFalse(reverted.pending)
        XCTAssertFalse(reverted.applyNow)
    }

    func testNoFormats() {
        let decision = FormatPicker.decide(options: [], target: 30, override: nil, active: nil, isRecording: false)
        XCTAssertNil(decision.choice)
        XCTAssertFalse(decision.applyNow)
    }

    func testDeduplicatesFormats() {
        let options = CameraFormatOption.deduplicated([
            format(1920, 1080, v420, 30), format(1920, 1080, v420, 30), format(1920, 1080, v420, 60),
            format(1920, 1080, yuvs, 30),
        ])
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(options[0].frameRates.map(\.max), [60, 30])
        XCTAssertEqual(options[0].menuRates, [60, 30])
    }

    func testFourCC() {
        XCTAssertEqual(FourCC.string(FourCC.code("420v")), "420v")
        XCTAssertEqual(FourCC.describe(FourCC.code("yuvs")), "4:2:2")
        XCTAssertEqual(FourCC.describe(FourCC.code("dmb1")), "MJPEG")
    }
}

final class CameraFormatStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "StageViewTests.CameraFormatStore"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testOverridesArePerCamera() {
        let store = CameraFormatStore(defaults: defaults)
        let camLink = FormatChoice(width: 1920, height: 1080, pixelFormat: FourCC.code("420v"), fps: 60)
        store.setOverride(camLink, for: "cam-link")
        XCTAssertEqual(store.override(for: "cam-link"), camLink)
        XCTAssertNil(store.override(for: "facetime"))

        // A new store on the same defaults (a relaunch) remembers it.
        XCTAssertEqual(CameraFormatStore(defaults: defaults).override(for: "cam-link"), camLink)

        store.setOverride(nil, for: "cam-link")
        XCTAssertNil(store.override(for: "cam-link"))
    }

    func testFrameRateTarget() {
        let store = CameraFormatStore(defaults: defaults)
        XCTAssertEqual(store.target, .fps30, "30 fps by default")
        store.target = .fps60
        XCTAssertEqual(CameraFormatStore(defaults: defaults).target, .fps60)
    }
}

final class CaptureCardDetectorTests: XCTestCase {
    func testRecognisesCaptureCards() {
        for name in ["Cam Link 4K", "Elgato Game Capture HD60 S+", "UltraStudio Recorder 3G", "AVerMedia Live Gamer Portable",
                     "USB Capture HDMI 4K+", "Blackmagic Design", "USB3.0 HDMI Video Capture"] {
            XCTAssertTrue(CaptureCardDetector.isCaptureCard(name: name), name)
        }
        XCTAssertTrue(CaptureCardDetector.isCaptureCard(name: "USB Video", manufacturer: "Magewell"))
    }

    func testCamerasAreNotCaptureCards() {
        for name in ["Canon Digital Camera", "FaceTime HD Camera", "MacBook Pro Camera", "Logitech BRIO",
                     "Elgato Facecam", "iPhone Camera", "OBS Virtual Camera"] {
            XCTAssertFalse(CaptureCardDetector.isCaptureCard(name: name), name)
        }
    }
}

final class FrameRateMeterTests: XCTestCase {
    func testMeasuresSteadyRate() {
        var meter = FrameRateMeter(window: 2)
        XCTAssertNil(meter.fps)
        for frame in 0..<120 { meter.add(Double(frame) / 30) }
        XCTAssertEqual(meter.fps ?? 0, 30, accuracy: 0.01)
    }

    func testWindowForgetsOldFrames() {
        var meter = FrameRateMeter(window: 2)
        for frame in 0..<60 { meter.add(Double(frame) / 30) }        // 2 s at 30
        let start = 59.0 / 30
        for frame in 1...30 { meter.add(start + Double(frame) / 15) } // then 2 s at 15
        XCTAssertEqual(meter.fps ?? 0, 15, accuracy: 0.6)
    }

    func testClockJumpStartsOver() {
        var meter = FrameRateMeter(window: 2)
        for frame in 0..<60 { meter.add(100 + Double(frame) / 30) }
        meter.add(1)
        XCTAssertNil(meter.fps, "a new source starts a new measurement")
    }

    func testRollingStats() {
        var stats = RollingStats(capacity: 100)
        for value in 1...100 { stats.add(Double(value)) }
        XCTAssertEqual(stats.average ?? 0, 50.5, accuracy: 0.001)
        XCTAssertEqual(stats.p95, 95)
        for _ in 0..<100 { stats.add(1) }
        XCTAssertEqual(stats.p95, 1, "old values roll out")
    }

    func testEventWindow() {
        var window = EventWindow(window: 10)
        for time in [0.0, 1, 2, 11, 12] { window.add(time) }
        XCTAssertEqual(window.count(now: 12), 3)
        XCTAssertEqual(window.count(now: 30), 0)
    }

    func testProbeGoesStaleWhenFramesStop() {
        let probe = SignalProbe()
        probe.reset(nominalFPS: 30)
        for frame in 0..<30 {
            probe.frame(at: Double(frame) / 30, size: CGSize(width: 1920, height: 1080),
                        processingTime: 0.004, now: 100 + Double(frame) / 30)
        }
        let live = probe.snapshot(now: 101)
        XCTAssertEqual(live.received, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(live.measuredFPS ?? 0, 30, accuracy: 0.01)
        XCTAssertEqual(live.lateFrames, 0)
        XCTAssertNil(probe.snapshot(now: 105).received, "no stale size after the frames stop")
        probe.reset()
        XCTAssertNil(probe.snapshot(now: 101).measuredFPS)
    }

    func testProbeCountsLateFrames() {
        let probe = SignalProbe()
        probe.reset(nominalFPS: 30)
        var time = 0.0
        for frame in 0..<60 {
            time += frame % 10 == 0 ? 3.0 / 30 : 1.0 / 30
            probe.frame(at: time, size: CGSize(width: 1280, height: 720), processingTime: 0.004, now: time)
        }
        XCTAssertEqual(probe.snapshot(now: time).lateFrames, 5, "the first frame has nothing to be late against")
    }
}

final class HealthEvaluatorTests: XCTestCase {
    private func sample(fps: Double, nominal: Double = 30, dropped: Int = 0, frames: Int = 300,
                        skipped: Int = 0, p95: Double = 0.005) -> HealthSample {
        HealthSample(measuredFPS: fps, nominalFPS: nominal, framesReceived: frames, droppedLate: dropped,
                     droppedOther: 0, lateFrames: 0, encoderSkipped: skipped, processingP95: p95)
    }

    func testAssess() {
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 29.9)).0, .good)
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 28)).0, .good, "93% of nominal is fine")
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 26)).0, .warning)
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 26)).1, .camera, "slow with no drops and fast processing: the camera")
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 26, p95: 0.05)).1, .processing)
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 10)).0, .bad)
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 30, dropped: 3)).0, .good, "1% drops is the limit")
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 30, dropped: 6)).0, .warning)
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 30, dropped: 6)).1, .processing, "late drops: StageView was busy")
        XCTAssertEqual(HealthEvaluator.assess(sample(fps: 30, skipped: 10)).1, .encoder)
    }

    func testShortDipDoesNotWarn() {
        var evaluator = HealthEvaluator()
        var t = 0.0
        for _ in 0..<5 { XCTAssertEqual(evaluator.update(sample(fps: 30), now: t), .good); t += 0.5 }
        for _ in 0..<5 { XCTAssertEqual(evaluator.update(sample(fps: 20), now: t), .good); t += 0.5 }  // 2.5 s
        for _ in 0..<5 { XCTAssertEqual(evaluator.update(sample(fps: 30), now: t), .good); t += 0.5 }
    }

    func testSustainedProblemWarnsAndClearsSlowly() {
        var evaluator = HealthEvaluator()
        var t = 0.0
        var level = SignalLevel.good
        while t < 3 { level = evaluator.update(sample(fps: 25), now: t); t += 0.5 }
        XCTAssertEqual(level, .good, "not yet 3 s")
        level = evaluator.update(sample(fps: 25), now: t)
        XCTAssertEqual(level, .warning)
        XCTAssertEqual(evaluator.cause, .camera)
        // Recovers, but the light stays amber for a while so it doesn't flap.
        let recovered = t + 0.5
        t = recovered
        while t < recovered + 4.5 { XCTAssertEqual(evaluator.update(sample(fps: 30), now: t), .warning); t += 0.5 }
        XCTAssertEqual(evaluator.update(sample(fps: 30), now: recovered + 5), .good)
        XCTAssertNil(evaluator.cause)
    }

    func testFlappingStaysAmber() {
        var evaluator = HealthEvaluator()
        var t = 0.0
        while t <= 3 { _ = evaluator.update(sample(fps: 20), now: t); t += 0.5 }
        XCTAssertEqual(evaluator.level, .warning)
        // Alternates good and bad every second: never clears.
        for cycle in 0..<10 {
            let fps: Double = cycle % 2 == 0 ? 30 : 20
            for _ in 0..<2 { XCTAssertEqual(evaluator.update(sample(fps: fps), now: t), .warning); t += 0.5 }
        }
    }

    func testRedThenAmber() {
        var evaluator = HealthEvaluator()
        var t = 0.0
        while t <= 3 { _ = evaluator.update(sample(fps: 10), now: t); t += 0.5 }
        XCTAssertEqual(evaluator.level, .bad)
        let better = t
        while t < better + 5 { _ = evaluator.update(sample(fps: 25), now: t); t += 0.5 }
        XCTAssertEqual(evaluator.update(sample(fps: 25), now: t), .warning)
    }
}

final class SignalWarningTests: XCTestCase {
    func testLowResolutionWarning() {
        let warnings = SignalWarnings.make(SignalFacts(received: CGSize(width: 1280, height: 720)))
        XCTAssertEqual(warnings, ["Camera delivers 1280×720; recording at 1080p won't add detail."])
    }

    func testHDMIHint() {
        let warnings = SignalWarnings.make(SignalFacts(received: CGSize(width: 1280, height: 720), isCaptureCard: true))
        XCTAssertEqual(warnings, ["Camera delivers 1280×720. Set the camera's HDMI output to 1080p or 4K."])
    }

    func testNoWarningsAt1080p() {
        let active = FormatChoice(width: 1920, height: 1080, pixelFormat: FourCC.code("420v"), fps: 30)
        let facts = SignalFacts(active: active, received: CGSize(width: 1920, height: 1080),
                                recordingSize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(SignalWarnings.make(facts), [])
    }

    func testMismatchAndPending() {
        let active = FormatChoice(width: 1920, height: 1080, pixelFormat: FourCC.code("420v"), fps: 30)
        let warnings = SignalWarnings.make(SignalFacts(active: active, received: CGSize(width: 3840, height: 2160),
                                                       recordingSize: CGSize(width: 1920, height: 1080), pending: true))
        XCTAssertEqual(warnings, [
            "The camera was set to 1920×1080 but sends 3840×2160.",
            "The camera now sends 3840×2160; this recording continues at 1920×1080.",
            "The new format applies when the recording stops.",
        ])
    }

    func testHealthWarningNamesCause() {
        let warnings = SignalWarnings.make(SignalFacts(health: .warning, cause: .camera, measuredFPS: 24, nominalFPS: 30))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].hasPrefix("Receiving 24 fps of 30 fps. The camera is sending fewer frames"))
    }
}
