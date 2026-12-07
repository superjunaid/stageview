import AVFoundation
import SwiftUI

/// The sizes the recording files are being written at.
struct RecordingSizes: Equatable {
    var program: CGSize
    var clean: CGSize?
    var isoCamera: CGSize?
}

/// Collects per-frame numbers on the capture queue; `CameraSignalInfo` reads them twice a second.
final class SignalProbe: @unchecked Sendable {
    enum DropReason { case late, outOfBuffers, discontinuity, other }

    struct Snapshot {
        var received: CGSize?
        var measuredFPS: Double?
        var frames: Int
        var droppedLate: Int
        var droppedOther: Int
        var lateFrames: Int
        var encoderSkipped: Int
        var encoderFailures: Int
        var processingAverage: Double?
        var processingP95: Double?
        var recording: RecordingSizes?
        /// The software look's measured extra time per frame, while it's on.
        var lookCostAverage: Double?
        /// What the web overlays add per frame (compositing), while one is on the camera.
        var overlayCostAverage: Double?
    }

    private let lock = NSLock()
    private var meter = FrameRateMeter(window: 2)
    private var processing = RollingStats(capacity: 120)
    private var frames = EventWindow(window: 10)
    private var droppedLate = EventWindow(window: 10)
    private var droppedOther = EventWindow(window: 10)
    private var late = EventWindow(window: 10)
    private var encoderSkips = EventWindow(window: 10)
    private var received: CGSize?
    private var lastTime: Double?
    private var nominalFPS: Double?
    private var recording: RecordingSizes?
    private var lastSkipped = 0
    private var encoderFailures = 0
    private var lookCost = RollingStats(capacity: 30)
    private var lookActive = false
    private var overlayCost = RollingStats(capacity: 30)
    private var overlaysActive = false

    /// Forgets everything: a new camera, a new format, or the camera stopped.
    func reset(nominalFPS: Double? = nil) {
        lock.withLock {
            meter.reset()
            processing.reset()
            frames.reset()
            droppedLate.reset()
            droppedOther.reset()
            late.reset()
            encoderSkips.reset()
            received = nil
            lastTime = nil
            self.nominalFPS = nominalFPS
            lookCost.reset()
            lookActive = false
            overlayCost.reset()
            overlaysActive = false
        }
    }

    /// Whether web overlays were on this frame, and their measured extra time when sampled.
    func overlays(active: Bool, cost: Double?) {
        lock.withLock {
            if !active, overlaysActive { overlayCost.reset() }
            overlaysActive = active
            if active, let cost { overlayCost.add(cost) }
        }
    }

    /// Whether the software look changed this frame, and its measured extra time when sampled.
    func look(active: Bool, cost: Double?) {
        lock.withLock {
            if !active, lookActive { lookCost.reset() }
            lookActive = active
            if active, let cost { lookCost.add(cost) }
        }
    }

    func setNominalFPS(_ fps: Double?) {
        lock.withLock { nominalFPS = fps }
    }

    /// A frame came in: its timestamp (seconds), size and how long the compositor took on it.
    func frame(at time: Double, size: CGSize, processingTime: Double, now: Double) {
        lock.withLock {
            meter.add(time)
            processing.add(processingTime)
            frames.add(now)
            received = size
            // A gap of more than one and a half frames: the camera was late (or skipped one).
            if let lastTime, let nominalFPS, nominalFPS > 0, time - lastTime > 1.5 / nominalFPS, time - lastTime < 1 {
                late.add(now)
            }
            lastTime = time
        }
    }

    func dropped(_ reason: DropReason, now: Double) {
        lock.withLock {
            if reason == .late || reason == .outOfBuffers { droppedLate.add(now) } else { droppedOther.add(now) }
        }
    }

    /// The recorder's running totals while recording; nil when not recording.
    func recorder(sizes: RecordingSizes?, skipped: Int, failures: Int, now: Double) {
        lock.withLock {
            recording = sizes
            guard sizes != nil else {
                lastSkipped = 0
                encoderFailures = 0
                return
            }
            if skipped > lastSkipped { for _ in lastSkipped..<skipped { encoderSkips.add(now) } }
            lastSkipped = skipped
            encoderFailures = failures
        }
    }

    func snapshot(now: Double) -> Snapshot {
        lock.withLock {
            // Nothing for a second: the camera stopped sending, so its numbers are stale.
            let stale = lastTime == nil || (frames.times.last.map { now - $0 > 1 } ?? true)
            return Snapshot(received: stale ? nil : received, measuredFPS: stale ? nil : meter.fps,
                            frames: frames.count(now: now), droppedLate: droppedLate.count(now: now),
                            droppedOther: droppedOther.count(now: now), lateFrames: late.count(now: now),
                            encoderSkipped: encoderSkips.count(now: now), encoderFailures: encoderFailures,
                            processingAverage: processing.average, processingP95: processing.p95,
                            recording: recording, lookCostAverage: stale || !lookActive ? nil : lookCost.average,
                            overlayCostAverage: stale || !overlaysActive ? nil : overlayCost.average)
        }
    }
}

/// What the camera offers, what StageView chose, what actually arrives and what gets recorded,
/// kept apart so the operator can tell where softness or stutter comes from. Main thread only.
final class CameraSignalInfo: ObservableObject {
    // The device.
    @Published private(set) var deviceName: String?
    @Published private(set) var uniqueID: String?
    @Published private(set) var model: String?
    @Published private(set) var manufacturer: String?
    @Published private(set) var transport: String?
    @Published private(set) var isCaptureCard = false
    @Published private(set) var isTestSource = false
    // Offers / selected.
    @Published private(set) var formats: [CameraFormatOption] = []
    @Published private(set) var active: FormatChoice?
    @Published private(set) var override: FormatChoice?
    @Published private(set) var pendingChoice: FormatChoice?
    @Published private(set) var overrideUnavailable = false
    // Received.
    @Published private(set) var received: CGSize?
    @Published private(set) var nominalFPS: Double?
    @Published private(set) var measuredFPS: Double?
    @Published private(set) var framesLast10s = 0
    @Published private(set) var droppedLast10s = 0
    @Published private(set) var droppedLateLast10s = 0
    @Published private(set) var lateLast10s = 0
    @Published private(set) var processingAverage: Double?
    @Published private(set) var processingP95: Double?
    /// The software look: its preset name when on (nil when off), and what it adds per frame.
    @Published private(set) var lookName: String?
    @Published private(set) var lookCost: Double?
    /// Web overlays on the camera: what compositing adds per frame (measured), and how the pages
    /// are being captured ("1 page at 30 fps, 3.1 ms per snapshot"), set by WebOverlays.
    @Published private(set) var overlayCost: Double?
    @Published var overlayCapture: String?
    // Recorded.
    @Published private(set) var recording: RecordingSizes?
    @Published private(set) var encoderSkippedLast10s = 0
    @Published private(set) var encoderFailures = 0
    // Verdict.
    @Published private(set) var level = SignalLevel.good
    @Published private(set) var cause: SignalCause?
    @Published private(set) var warnings: [String] = []
    @Published private(set) var running = false

    let probe = SignalProbe()
    private var evaluator = HealthEvaluator()
    private var timer: Timer?

    var activeSize: CGSize? { active.map { CGSize(width: $0.width, height: $0.height) } }

    // MARK: Updates from CameraController

    /// A camera was picked (or reconnected): forget everything measured from the last one.
    func select(device: AVCaptureDevice?, formats: [CameraFormatOption], override: FormatChoice?,
                decision: FormatDecision?) {
        deviceName = device?.localizedName
        uniqueID = device?.uniqueID
        model = device?.modelID
        manufacturer = device?.manufacturer
        transport = device.map(Self.transport)
        isCaptureCard = device.map(Self.isCaptureCard) ?? false
        isTestSource = false
        self.formats = formats
        self.override = override
        pendingChoice = nil
        overrideUnavailable = decision?.overrideUnavailable ?? false
        active = nil
        nominalFPS = nil
        clearLive()
    }

    /// The test video stands in for a camera.
    func selectTestSource(size: CGSize?, fps: Double?) {
        deviceName = "Test video"
        uniqueID = nil
        model = nil
        manufacturer = nil
        transport = "Video file"
        isCaptureCard = false
        isTestSource = true
        let option = size.map {
            CameraFormatOption(width: Int($0.width), height: Int($0.height), pixelFormat: FourCC.code("BGRA"),
                               frameRates: [FrameRateRange(min: fps ?? 30, max: fps ?? 30)])
        }
        formats = option.map { [$0] } ?? []
        active = option.map { FormatChoice($0, fps: fps ?? 30) }
        override = nil
        pendingChoice = nil
        overrideUnavailable = false
        nominalFPS = fps
        probe.setNominalFPS(fps)
        clearLive()
    }

    /// What the camera is really running at after StageView configured it.
    func configured(active: FormatChoice?) {
        self.active = active
        nominalFPS = active?.fps
        pendingChoice = nil
        probe.setNominalFPS(active?.fps)
        refresh()
    }

    func setOverride(_ choice: FormatChoice?, unavailable: Bool) {
        override = choice
        overrideUnavailable = unavailable
        refresh()
    }

    /// A format change waiting for the recording to stop.
    func setPending(_ choice: FormatChoice?) {
        pendingChoice = choice
        refresh()
    }

    /// The software look changed (on/off or preset).
    func setLook(_ look: CameraLook) {
        let name = look.enabled && !look.settings.isNeutral ? look.preset.label : nil
        if lookName != name { lookName = name }
    }

    /// No camera at all.
    func clear() {
        select(device: nil, formats: [], override: nil, decision: nil)
    }

    // MARK: Polling

    func startPolling() {
        guard timer == nil else { return }
        running = true
        evaluator.reset()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
        running = false
        clearLive()
    }

    private func clearLive() {
        probe.reset(nominalFPS: nominalFPS)
        evaluator.reset()
        received = nil
        measuredFPS = nil
        framesLast10s = 0
        droppedLast10s = 0
        droppedLateLast10s = 0
        lateLast10s = 0
        processingAverage = nil
        processingP95 = nil
        lookCost = nil
        overlayCost = nil
        recording = nil
        encoderSkippedLast10s = 0
        encoderFailures = 0
        level = .good
        cause = nil
        warnings = makeWarnings()
    }

    func refresh() {
        let now = CACurrentMediaTime()
        let snap = probe.snapshot(now: now)
        update(\.received, snap.received)
        update(\.measuredFPS, snap.measuredFPS.map { ($0 * 10).rounded() / 10 })
        update(\.framesLast10s, snap.frames)
        update(\.droppedLast10s, snap.droppedLate + snap.droppedOther)
        update(\.droppedLateLast10s, snap.droppedLate)
        update(\.lateLast10s, snap.lateFrames)
        update(\.processingAverage, snap.processingAverage.map { ($0 * 10_000).rounded() / 10_000 })
        update(\.processingP95, snap.processingP95.map { ($0 * 10_000).rounded() / 10_000 })
        update(\.lookCost, snap.lookCostAverage.map { ($0 * 10_000).rounded() / 10_000 })
        update(\.overlayCost, snap.overlayCostAverage.map { ($0 * 10_000).rounded() / 10_000 })
        update(\.recording, snap.recording)
        update(\.encoderSkippedLast10s, snap.encoderSkipped)
        update(\.encoderFailures, snap.encoderFailures)
        if running, snap.received != nil {
            let sample = HealthSample(measuredFPS: snap.measuredFPS, nominalFPS: nominalFPS,
                                      framesReceived: snap.frames, droppedLate: snap.droppedLate,
                                      droppedOther: snap.droppedOther, lateFrames: snap.lateFrames,
                                      encoderSkipped: snap.encoderSkipped, processingP95: snap.processingP95)
            update(\.level, evaluator.update(sample, now: now))
            update(\.cause, evaluator.cause)
        } else {
            evaluator.reset()
            update(\.level, .good)
            update(\.cause, nil)
        }
        update(\.warnings, makeWarnings())
    }

    /// Publishes only real changes, so views showing the numbers don't redraw twice a second for nothing.
    private func update<Value: Equatable>(_ path: ReferenceWritableKeyPath<CameraSignalInfo, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    private func makeWarnings() -> [String] {
        SignalWarnings.make(SignalFacts(
            offered: formats, active: active, received: received,
            recordingSize: recording?.program, isCaptureCard: isCaptureCard,
            pending: pendingChoice != nil, overrideUnavailable: overrideUnavailable,
            health: level, cause: cause, measuredFPS: measuredFPS, nominalFPS: nominalFPS,
            isTestSource: isTestSource))
    }

    // MARK: Device facts

    static func isCaptureCard(_ device: AVCaptureDevice) -> Bool {
        CaptureCardDetector.isCaptureCard(name: device.localizedName, model: device.modelID,
                                          manufacturer: device.manufacturer)
    }

    static func transport(_ device: AVCaptureDevice) -> String {
        if device.deviceType == .continuityCamera { return "Continuity Camera" }
        switch FourCC.string(UInt32(bitPattern: device.transportType)) {
        case "bltn": return "Built-in"
        case "usb ": return "USB"
        case "pci ": return "PCI"
        case "thun": return "Thunderbolt"
        case "virt": return "Virtual"
        case "wifi", "airp": return "Wireless"
        case "0": return device.deviceType == .builtInWideAngleCamera ? "Built-in" : "Unknown"
        case let other: return other.trimmingCharacters(in: .whitespaces)
        }
    }

    /// Every format the device offers, merged.
    static func formats(of device: AVCaptureDevice) -> [CameraFormatOption] {
        CameraFormatOption.deduplicated(device.formats.compactMap(option))
    }

    static func option(_ format: AVCaptureDevice.Format) -> CameraFormatOption? {
        guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return CameraFormatOption(
            width: Int(dimensions.width), height: Int(dimensions.height),
            pixelFormat: CMFormatDescriptionGetMediaSubType(format.formatDescription),
            frameRates: format.videoSupportedFrameRateRanges.map {
                FrameRateRange(min: $0.minFrameRate, max: $0.maxFrameRate)
            })
    }

    /// What the device is running now.
    static func activeChoice(of device: AVCaptureDevice) -> FormatChoice? {
        guard let option = option(device.activeFormat) else { return nil }
        let duration = device.activeVideoMinFrameDuration
        let fps = duration.isNumeric && duration.seconds > 0 ? 1 / duration.seconds : option.maxFPS
        return FormatChoice(option, fps: (fps * 100).rounded() / 100)
    }

    /// The device format for `choice` and the frame duration that gives its rate, kept inside
    /// what the format allows (an unsupported duration raises an exception).
    static func deviceFormat(for choice: FormatChoice, in device: AVCaptureDevice) -> (AVCaptureDevice.Format, CMTime)? {
        for format in device.formats {
            guard let option = option(format), option.width == choice.width, option.height == choice.height,
                  option.pixelFormat == choice.pixelFormat,
                  let range = format.videoSupportedFrameRateRanges.first(where: {
                      FrameRateRange(min: $0.minFrameRate, max: $0.maxFrameRate).supports(choice.fps)
                  }) else { continue }
            var duration: CMTime
            if choice.fps >= range.maxFrameRate * 0.99 {
                duration = range.minFrameDuration
            } else if choice.fps <= range.minFrameRate * 1.01 {
                duration = range.maxFrameDuration
            } else {
                duration = CMTime(value: 1000, timescale: CMTimeScale(choice.fps * 1000))
            }
            if CMTimeCompare(duration, range.minFrameDuration) < 0 { duration = range.minFrameDuration }
            if CMTimeCompare(duration, range.maxFrameDuration) > 0 { duration = range.maxFrameDuration }
            return (format, duration)
        }
        return nil
    }
}
