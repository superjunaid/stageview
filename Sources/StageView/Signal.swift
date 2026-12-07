import CoreMedia
import Foundation

// What the camera really sends, and how well the pipeline keeps up. Everything here is plain
// values and pure functions so it can be tested without a camera; Camera.swift feeds it from
// AVFoundation and SignalUI.swift shows it.

// MARK: - Formats

/// A frame rate range a camera format offers, in frames per second.
struct FrameRateRange: Hashable, Codable {
    var min: Double
    var max: Double

    /// Whether the range can run at `fps`. 29.97 counts as 30 (cameras report either).
    func supports(_ fps: Double) -> Bool {
        fps >= min * 0.99 && fps <= max * 1.01 + 0.01
    }
}

/// One format a camera offers: its size, the pixel format it sends, and its frame rates.
/// AVFoundation lists near-duplicates (the same size and pixel format with different colour
/// spaces); those are merged into one option.
struct CameraFormatOption: Hashable, Codable, Identifiable {
    var width: Int
    var height: Int
    /// The four-character code of what the camera sends, e.g. '420v'.
    var pixelFormat: UInt32
    var frameRates: [FrameRateRange]

    var id: String { "\(width)x\(height)-\(fourCC)" }
    var area: Int { width * height }
    var maxFPS: Double { frameRates.map(\.max).max() ?? 0 }
    var fourCC: String { FourCC.string(pixelFormat) }

    func supports(_ fps: Double) -> Bool { frameRates.contains { $0.supports(fps) } }

    /// The rates worth offering in a menu: each range's top rate plus the common rates it covers.
    var menuRates: [Double] {
        var rates = Set(frameRates.map { ($0.max * 100).rounded() / 100 })
        for common in FrameRateTarget.allCases.map(\.fps) where supports(common) {
            if !rates.contains(where: { abs($0 - common) < 0.1 }) { rates.insert(common) }
        }
        return rates.sorted(by: >)
    }

    /// Merges formats that differ only in ways StageView doesn't care about.
    static func deduplicated(_ options: [CameraFormatOption]) -> [CameraFormatOption] {
        var merged: [String: CameraFormatOption] = [:]
        var order: [String] = []
        for option in options {
            if var existing = merged[option.id] {
                for range in option.frameRates where !existing.frameRates.contains(range) {
                    existing.frameRates.append(range)
                }
                merged[option.id] = existing
            } else {
                merged[option.id] = option
                order.append(option.id)
            }
        }
        return order.compactMap { merged[$0] }.map { option in
            var option = option
            option.frameRates.sort { $0.max > $1.max }
            return option
        }
    }
}

enum FourCC {
    static func string(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return String(code) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func code(_ string: String) -> UInt32 {
        string.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// How much work it is to turn a format into the BGRA frames StageView composites.
    /// 4:2:0 biplanar is what Apple's pipeline uses natively; 4:2:2 packed is close behind;
    /// compressed formats (MJPEG and friends) need a decode on every frame.
    static func cost(_ code: UInt32) -> Int {
        switch string(code) {
        case "420v", "420f": return 0
        case "2vuy", "yuvs", "x420", "xf20", "BGRA", "32BG": return 1
        case "dmb1", "jpeg", "avc1", "hvc1", "mjpa", "mjpb": return 3
        default: return 2
        }
    }

    /// Plain words for the pixel format.
    static func describe(_ code: UInt32) -> String {
        switch string(code) {
        case "420v", "420f": return "4:2:0"
        case "x420", "xf20": return "4:2:0 10-bit"
        case "2vuy", "yuvs": return "4:2:2"
        case "BGRA", "32BG": return "RGB"
        case "dmb1", "jpeg", "mjpa", "mjpb": return "MJPEG"
        case "avc1": return "H.264"
        case "hvc1": return "HEVC"
        default: return string(code)
        }
    }
}

/// The frame rate StageView aims for when it picks a format.
enum FrameRateTarget: Int, CaseIterable, Identifiable {
    case fps24 = 24, fps25 = 25, fps30 = 30, fps60 = 60

    var id: Int { rawValue }
    var fps: Double { Double(rawValue) }
    var label: String { "\(rawValue) fps" }
}

/// A format plus the frame rate to run it at.
struct FormatChoice: Hashable, Codable {
    var width: Int
    var height: Int
    var pixelFormat: UInt32
    var fps: Double

    init(_ option: CameraFormatOption, fps: Double) {
        width = option.width
        height = option.height
        pixelFormat = option.pixelFormat
        self.fps = fps
    }

    init(width: Int, height: Int, pixelFormat: UInt32, fps: Double) {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.fps = fps
    }

    var optionID: String { "\(width)x\(height)-\(FourCC.string(pixelFormat))" }

    func matches(_ other: FormatChoice) -> Bool {
        width == other.width && height == other.height && pixelFormat == other.pixelFormat && abs(fps - other.fps) < 0.1
    }

    var label: String {
        "\(width)×\(height) · \(SignalFormat.fps(fps)) · \(FourCC.describe(pixelFormat))"
    }
}

/// What to do about the camera format, decided by `FormatPicker.decide`.
struct FormatDecision: Equatable {
    /// The format StageView wants. Nil when the camera lists no usable format.
    var choice: FormatChoice?
    /// Change the camera now (false while recording, or when it already runs this format).
    var applyNow: Bool
    /// A different format is waiting for the recording to stop.
    var pending: Bool
    /// The saved choice for this camera isn't offered any more, so the best format is used.
    var overrideUnavailable: Bool
}

enum FormatPicker {
    /// Automatic stops at 1080p: 4K makes keying, encoding and PodGlue uploads about 4x heavier,
    /// so it is a deliberate choice in Signal settings. Larger formats count only when a camera
    /// offers nothing up to 1080p at the target rate.
    static let automaticMaxHeight = 1080

    /// The best format for `target` fps: the highest resolution up to 1080p that sustains it,
    /// then the format cheapest to decode. When nothing reaches the target, the fastest formats compete.
    static func best(_ options: [CameraFormatOption], target: Double) -> FormatChoice? {
        guard !options.isEmpty else { return nil }
        // Up to 1080p first; a larger format only when nothing up to 1080p holds the target rate
        // (keeping the frame rate matters more than staying small).
        var candidates = options.filter { $0.height <= automaticMaxHeight && $0.supports(target) }
        if candidates.isEmpty { candidates = options.filter { $0.supports(target) } }
        if candidates.isEmpty {
            let fastest = options.map(\.maxFPS).max() ?? 0
            candidates = options.filter { $0.maxFPS >= fastest * 0.99 }
        }
        let pick = candidates.min { a, b in
            if a.area != b.area { return a.area > b.area }
            let costA = FourCC.cost(a.pixelFormat), costB = FourCC.cost(b.pixelFormat)
            if costA != costB { return costA < costB }
            return a.maxFPS > b.maxFPS
        }
        guard let pick else { return nil }
        return FormatChoice(pick, fps: rate(for: pick, target: target))
    }

    /// The rate to run `option` at for `target`: the target itself, or the closest it offers.
    static func rate(for option: CameraFormatOption, target: Double) -> Double {
        if let range = option.frameRates.first(where: { $0.supports(target) }) {
            // A 29.97 camera asked for 30 runs at 29.97.
            return Swift.min(target, range.max)
        }
        return option.frameRates.map { Swift.min(Swift.max(target, $0.min), $0.max) }
            .min { abs($0 - target) < abs($1 - target) } ?? target
    }

    /// The saved choice, if the camera still offers it.
    static func resolve(_ override: FormatChoice, in options: [CameraFormatOption]) -> FormatChoice? {
        guard let option = options.first(where: {
            $0.width == override.width && $0.height == override.height && $0.pixelFormat == override.pixelFormat
        }), option.supports(override.fps) else { return nil }
        return FormatChoice(option, fps: override.fps)
    }

    /// Picks the format and whether to switch to it now. Never switches while recording:
    /// the change waits until the recording stops.
    static func decide(options: [CameraFormatOption], target: Double, override: FormatChoice?,
                       active: FormatChoice?, isRecording: Bool) -> FormatDecision {
        var choice: FormatChoice?
        var unavailable = false
        if let override {
            choice = resolve(override, in: options)
            unavailable = choice == nil
        }
        if choice == nil { choice = best(options, target: target) }
        guard let choice else {
            return FormatDecision(choice: nil, applyNow: false, pending: false, overrideUnavailable: unavailable)
        }
        let differs = active.map { !$0.matches(choice) } ?? true
        return FormatDecision(choice: choice, applyNow: differs && !isRecording,
                              pending: differs && isRecording, overrideUnavailable: unavailable)
    }
}

// MARK: - Saved choices

/// The format chosen by hand for each camera, by its uniqueID, and the frame rate target.
struct CameraFormatStore {
    static let overridesKey = "cameraFormatOverrides"
    static let targetKey = "cameraFrameRateTarget"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func override(for cameraID: String) -> FormatChoice? {
        guard let data = (defaults.dictionary(forKey: Self.overridesKey) as? [String: Data])?[cameraID] else { return nil }
        return try? JSONDecoder().decode(FormatChoice.self, from: data)
    }

    func setOverride(_ choice: FormatChoice?, for cameraID: String) {
        var all = defaults.dictionary(forKey: Self.overridesKey) as? [String: Data] ?? [:]
        all[cameraID] = choice.flatMap { try? JSONEncoder().encode($0) }
        defaults.set(all, forKey: Self.overridesKey)
    }

    var target: FrameRateTarget {
        get { FrameRateTarget(rawValue: defaults.integer(forKey: Self.targetKey)) ?? .fps30 }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.targetKey) }
    }
}

// MARK: - Capture cards

/// Recognises HDMI capture devices (Cam Link and friends) by name. They show up as ordinary
/// USB cameras, so the name and model are all there is to go on.
enum CaptureCardDetector {
    /// Words that mark a capture device. Keep the list here, in one place.
    static let keywords = [
        "cam link", "camlink", "elgato", "capture", "hdmi", "ultrastudio", "blackmagic", "avermedia",
        "live gamer", "magewell", "usb capture", "macrosilicon", "ms2109", "ms2130", "atem", "video grabber",
    ]
    /// Products from those makers that are webcams, not capture devices.
    static let exclusions = ["facecam", "webcam"]

    static func isCaptureCard(name: String, model: String = "", manufacturer: String = "") -> Bool {
        let text = [name, model, manufacturer].joined(separator: " ").lowercased()
        if exclusions.contains(where: text.contains) { return false }
        return keywords.contains(where: text.contains)
    }
}

// MARK: - Measuring

/// Frames per second over a sliding window of presentation timestamps (seconds).
struct FrameRateMeter {
    var window: Double = 2
    private(set) var times: [Double] = []

    init(window: Double = 2) {
        self.window = window
    }

    mutating func add(_ time: Double) {
        if let last = times.last, time < last { times.removeAll() }  // the clock jumped back (a new source)
        times.append(time)
        let cutoff = time - window
        if let first = times.firstIndex(where: { $0 >= cutoff }), first > 0 { times.removeFirst(first) }
    }

    /// Nil until there are a few frames to go on.
    var fps: Double? {
        guard times.count >= 3, let first = times.first, let last = times.last, last > first else { return nil }
        return Double(times.count - 1) / (last - first)
    }

    mutating func reset() { times.removeAll() }
}

/// Average and 95th percentile of the last `capacity` values.
struct RollingStats {
    let capacity: Int
    private(set) var values: [Double] = []
    private var next = 0

    init(capacity: Int = 120) {
        self.capacity = capacity
    }

    mutating func add(_ value: Double) {
        if values.count < capacity {
            values.append(value)
        } else {
            values[next] = value
            next = (next + 1) % capacity
        }
    }

    var average: Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }

    var p95: Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
    }

    mutating func reset() {
        values.removeAll()
        next = 0
    }
}

/// Counts events with timestamps over a sliding window (seconds).
struct EventWindow {
    var window: Double
    private(set) var times: [Double] = []

    init(window: Double = 10) {
        self.window = window
    }

    mutating func add(_ time: Double) {
        times.append(time)
    }

    mutating func count(now: Double) -> Int {
        let cutoff = now - window
        if let first = times.firstIndex(where: { $0 >= cutoff }) {
            if first > 0 { times.removeFirst(first) }
        } else {
            times.removeAll()
        }
        return times.count
    }

    mutating func reset() { times.removeAll() }
}

// MARK: - Health

/// Where a problem most likely comes from.
enum SignalCause: String {
    case camera, processing, encoder

    var explanation: String {
        switch self {
        case .camera: return "The camera is sending fewer frames than it should (often low light, or the cable or capture device)."
        case .processing: return "This Mac can't keep up with the picture processing (green screen, graphics) at this format."
        case .encoder: return "The recording can't keep up; frames are being skipped in the file."
        }
    }
}

enum SignalLevel: Int, Comparable {
    case good, warning, bad

    static func < (a: SignalLevel, b: SignalLevel) -> Bool { a.rawValue < b.rawValue }
}

/// One look at the numbers, taken every half second.
struct HealthSample {
    var measuredFPS: Double?
    var nominalFPS: Double?
    /// Over the last 10 seconds.
    var framesReceived: Int
    var droppedLate: Int
    var droppedOther: Int
    var lateFrames: Int
    var encoderSkipped: Int
    var processingP95: Double?
}

/// Turns samples into a steady green / amber / red: a problem has to last `raiseAfter` seconds
/// before it shows, and has to be gone for `clearAfter` seconds before it clears, so one hiccup
/// doesn't flash the light.
struct HealthEvaluator {
    var raiseAfter: Double = 3
    var clearAfter: Double = 5
    private(set) var level = SignalLevel.good
    private(set) var cause: SignalCause?
    private var problemSince: Double?
    private var belowSince: Double?

    /// The level these numbers show on their own, and the likely cause.
    static func assess(_ sample: HealthSample) -> (SignalLevel, SignalCause?) {
        var level = SignalLevel.good
        var causes: [SignalCause] = []
        let total = max(sample.framesReceived + sample.droppedLate + sample.droppedOther, 1)
        let dropRatio = Double(sample.droppedLate + sample.droppedOther) / Double(total)
        if dropRatio > 0.01 {
            level = max(level, dropRatio > 0.1 ? .bad : .warning)
            // Late or out-of-buffer drops mean frames arrived but StageView was still busy.
            causes.append(sample.droppedLate >= sample.droppedOther ? .processing : .camera)
        }
        if let measured = sample.measuredFPS, let nominal = sample.nominalFPS, nominal > 0, measured < nominal * 0.9 {
            level = max(level, measured < nominal * 0.5 ? .bad : .warning)
            if let p95 = sample.processingP95, p95 > 1 / nominal {
                causes.append(.processing)
            } else if dropRatio <= 0.01 {
                causes.append(.camera)
            }
        }
        let skipRatio = Double(sample.encoderSkipped) / Double(max(sample.framesReceived, 1))
        if skipRatio > 0.01 {
            level = max(level, skipRatio > 0.1 ? .bad : .warning)
            causes.append(.encoder)
        }
        return (level, causes.first)
    }

    mutating func update(_ sample: HealthSample, now: Double) -> SignalLevel {
        let (raw, rawCause) = Self.assess(sample)
        // Raising: the problem has to last.
        if raw > .good {
            let since = problemSince ?? now
            problemSince = since
            if raw > level, now - since >= raiseAfter {
                level = raw
                belowSince = nil
            }
            if level > .good, let rawCause { cause = rawCause }
        } else {
            problemSince = nil
        }
        // Lowering (to amber, or clearing): the numbers have to stay better for a while.
        if raw < level {
            let since = belowSince ?? now
            belowSince = since
            if now - since >= clearAfter {
                level = raw
                belowSince = nil
                if level == .good { cause = nil }
            }
        } else {
            belowSince = nil
        }
        return level
    }

    mutating func reset() {
        self = HealthEvaluator(raiseAfter: raiseAfter, clearAfter: clearAfter)
    }
}

// MARK: - Warnings

/// The facts the warnings are made from.
struct SignalFacts {
    var offered: [CameraFormatOption] = []
    var active: FormatChoice?
    var received: CGSize?
    var recordingSize: CGSize?
    var isCaptureCard = false
    var pending = false
    var overrideUnavailable = false
    var health = SignalLevel.good
    var cause: SignalCause?
    var measuredFPS: Double?
    var nominalFPS: Double?
    var isTestSource = false
}

enum SignalWarnings {
    static func make(_ facts: SignalFacts) -> [String] {
        var warnings: [String] = []
        if let received = facts.received {
            let size = SignalFormat.size(received)
            if received.height < 1080 {
                if facts.isCaptureCard {
                    warnings.append("Camera delivers \(size). Set the camera's HDMI output to 1080p or 4K.")
                } else {
                    warnings.append("Camera delivers \(size); recording at 1080p won't add detail.")
                }
            }
            if let active = facts.active, !facts.isTestSource,
               Int(received.width) != active.width || Int(received.height) != active.height {
                warnings.append("The camera was set to \(active.width)×\(active.height) but sends \(size).")
            }
            if let best = facts.offered.max(by: { $0.area < $1.area }),
               best.area > Int(received.width * received.height), facts.active == nil, !facts.isTestSource {
                warnings.append("The camera offers \(best.width)×\(best.height) but StageView receives \(size).")
            }
            if let recorded = facts.recordingSize, recorded != received {
                warnings.append("The camera now sends \(size); this recording continues at \(SignalFormat.size(recorded)).")
            }
        }
        if facts.overrideUnavailable {
            warnings.append("The format chosen for this camera isn't offered any more; using the best one instead.")
        }
        if facts.pending {
            warnings.append("The new format applies when the recording stops.")
        }
        if facts.health > .good {
            let rate = facts.measuredFPS.map { "Receiving \(SignalFormat.fps($0))" } ?? "Frames are being lost"
            let nominal = facts.nominalFPS.map { " of \(SignalFormat.fps($0))" } ?? ""
            warnings.append("\(rate)\(nominal). \(facts.cause?.explanation ?? "")".trimmingCharacters(in: .whitespaces))
        }
        return warnings
    }
}

enum SignalFormat {
    static func size(_ size: CGSize) -> String { "\(Int(size.width))×\(Int(size.height))" }

    static func fps(_ fps: Double) -> String {
        abs(fps - fps.rounded()) < 0.05 ? "\(Int(fps.rounded())) fps" : String(format: "%.2f fps", fps)
    }
}
