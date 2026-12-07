import CoreImage
import SwiftUI
import Foundation

// Picture Quality: a software look on the camera picture (exposure, contrast, saturation,
// software warmth, tint, mild sharpening). It changes the pixels StageView receives, never the
// camera's own exposure or white balance. Off by default; a neutral look is skipped entirely,
// so turning it off (or zeroing it) gives back exactly the picture StageView showed before.
//
// Order in the program (decided in the PRD): the green-screen key and person mask are built
// from the untouched camera buffer, the look goes on the camera (the foreground) only, then the
// replacement background goes behind it ungraded, then lower thirds and titles go on top
// ungraded. Clean and ISO files get the untouched camera buffer.

// MARK: - Settings

/// One look: every value 0 is neutral (no change at all).
struct LookSettings: Codable, Equatable {
    /// Exposure appearance in stops (EV).
    var exposure: Double = 0
    /// -0.3 (flatter) to 0.3 (punchier).
    var contrast: Double = 0
    /// -0.5 (greyer) to 0.5 (richer). Positive values use vibrance, which spares skin tones.
    var saturation: Double = 0
    /// Software warmth: -1 (cooler) to 1 (warmer), about ±1500 K of colour temperature compensation.
    var warmth: Double = 0
    /// -1 (green) to 1 (magenta).
    var tint: Double = 0
    /// Mild sharpening, 0 to 1 (capped well below halo territory).
    var sharpness: Double = 0

    static let neutral = LookSettings()

    static let exposureRange = -1.0...1.0
    static let contrastRange = -0.3...0.3
    static let saturationRange = -0.5...0.5
    static let warmthRange = -1.0...1.0
    static let tintRange = -1.0...1.0
    static let sharpnessRange = 0.0...1.0

    /// Values this close to 0 count as 0 (slider noise), so a zeroed look is a true bypass.
    static let epsilon = 0.0005

    var isNeutral: Bool {
        [exposure, contrast, saturation, warmth, tint, sharpness].allSatisfy { abs($0) < Self.epsilon }
    }

    /// Kept inside the safe ranges (older or hand-edited saved values can't push past them).
    func clamped() -> LookSettings {
        func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : 0
        }
        return LookSettings(exposure: clamp(exposure, Self.exposureRange), contrast: clamp(contrast, Self.contrastRange),
                            saturation: clamp(saturation, Self.saturationRange), warmth: clamp(warmth, Self.warmthRange),
                            tint: clamp(tint, Self.tintRange), sharpness: clamp(sharpness, Self.sharpnessRange))
    }

    /// Part way from `self` to `other` (0 = self, 1 = other), for preset crossfades.
    func interpolated(to other: LookSettings, _ t: Double) -> LookSettings {
        let t = min(max(t, 0), 1)
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * t }
        return LookSettings(exposure: mix(exposure, other.exposure), contrast: mix(contrast, other.contrast),
                            saturation: mix(saturation, other.saturation), warmth: mix(warmth, other.warmth),
                            tint: mix(tint, other.tint), sharpness: mix(sharpness, other.sharpness))
    }

    func approximatelyEquals(_ other: LookSettings) -> Bool {
        let a = [exposure, contrast, saturation, warmth, tint, sharpness]
        let b = [other.exposure, other.contrast, other.saturation, other.warmth, other.tint, other.sharpness]
        return zip(a, b).allSatisfy { abs($0 - $1) < 0.005 }
    }

    init(exposure: Double = 0, contrast: Double = 0, saturation: Double = 0, warmth: Double = 0, tint: Double = 0,
         sharpness: Double = 0) {
        self.exposure = exposure
        self.contrast = contrast
        self.saturation = saturation
        self.warmth = warmth
        self.tint = tint
        self.sharpness = sharpness
    }

    // Missing keys (an older or newer save) fall back to neutral rather than failing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0
    }
}

/// Deliberately conservative starting points, not universal corrections.
enum LookPreset: String, Codable, CaseIterable, Identifiable {
    case natural, broadcast, warmStudio, vibrant, custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .natural: return "Natural"
        case .broadcast: return "Broadcast"
        case .warmStudio: return "Warm Studio"
        case .vibrant: return "Vibrant"
        case .custom: return "Custom"
        }
    }

    /// The preset's values; Custom has none of its own (it's whatever the sliders say).
    var settings: LookSettings? {
        switch self {
        case .natural: return LookSettings(contrast: 0.03)
        case .broadcast: return LookSettings(contrast: 0.08, saturation: 0.12, sharpness: 0.35)
        case .warmStudio: return LookSettings(contrast: 0.04, saturation: 0.05, warmth: 0.3)
        case .vibrant: return LookSettings(contrast: 0.06, saturation: 0.3, sharpness: 0.15)
        case .custom: return nil
        }
    }

    /// The named preset these values match, or Custom.
    static func matching(_ settings: LookSettings) -> LookPreset {
        allCases.first { $0.settings.map(settings.approximatelyEquals) ?? false } ?? .custom
    }

    /// A preset by name, as a remote or Stream Deck would send it ("broadcast", "Warm Studio", "warm-studio").
    static func named(_ name: String) -> LookPreset? {
        let key = name.lowercased().filter { $0.isLetter }
        return allCases.first { $0 != .custom && ($0.rawValue.lowercased() == key || $0.label.lowercased().filter(\.isLetter) == key) }
    }
}

/// What's saved for a camera: whether the look is on, which preset, and the values.
struct CameraLook: Codable, Equatable {
    static let currentVersion = 1

    var version = CameraLook.currentVersion
    var enabled = false
    var preset = LookPreset.natural
    var settings = LookPreset.natural.settings ?? .neutral

    /// What the program gets: the values when on, neutral (bypass) when off.
    var effective: LookSettings { enabled ? settings : .neutral }

    static let `default` = CameraLook()

    init(enabled: Bool = false, preset: LookPreset = .natural, settings: LookSettings? = nil) {
        self.enabled = enabled
        self.preset = preset
        self.settings = (settings ?? preset.settings ?? .neutral).clamped()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        // An unknown preset name (from a newer version) keeps its values as Custom.
        let presetName = try c.decodeIfPresent(String.self, forKey: .preset)
        let decodedSettings = try c.decodeIfPresent(LookSettings.self, forKey: .settings)
        let named = presetName.flatMap(LookPreset.init(rawValue:))
        settings = (decodedSettings ?? named?.settings ?? LookPreset.natural.settings ?? .neutral).clamped()
        preset = named ?? (presetName == nil && decodedSettings == nil ? .natural : .custom)
        version = Self.currentVersion
    }
}

// MARK: - Saved looks

/// The look for each camera by its uniqueID, plus a global one for cameras without their own
/// (and for the test video). Same shape as `CameraFormatStore`.
struct CameraLookStore {
    static let perCameraKey = "cameraLooks"
    static let globalKey = "cameraLookGlobal"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The camera's own look, else the global one, else the default (off, Natural).
    func look(for cameraID: String?) -> CameraLook {
        if let cameraID, let data = (defaults.dictionary(forKey: Self.perCameraKey) as? [String: Data])?[cameraID],
           let look = try? JSONDecoder().decode(CameraLook.self, from: data) {
            return look
        }
        return globalLook
    }

    var globalLook: CameraLook {
        guard let data = defaults.data(forKey: Self.globalKey),
              let look = try? JSONDecoder().decode(CameraLook.self, from: data) else { return .default }
        return look
    }

    func hasOwnLook(_ cameraID: String) -> Bool {
        (defaults.dictionary(forKey: Self.perCameraKey) as? [String: Data])?[cameraID] != nil
    }

    /// Saves for this camera and as the global fallback (a new camera starts from the last look).
    func setLook(_ look: CameraLook, for cameraID: String?) {
        guard let data = try? JSONEncoder().encode(look) else { return }
        if let cameraID {
            var all = defaults.dictionary(forKey: Self.perCameraKey) as? [String: Data] ?? [:]
            all[cameraID] = data
            defaults.set(all, forKey: Self.perCameraKey)
        }
        defaults.set(data, forKey: Self.globalKey)
    }
}

// MARK: - Processing (capture queue)

/// Holds the look the capture queue applies, behind a lock so each frame reads one consistent
/// snapshot. Preset switches fade the values over 0.3 s (one render per frame either way, so no
/// frame is dropped or doubled); slider moves apply on the next frame.
final class LookProcessor: @unchecked Sendable {
    static let fadeDuration = 0.3

    private let lock = NSLock()
    private var current = LookSettings.neutral
    private var from = LookSettings.neutral
    private var target = LookSettings.neutral
    private var progress = 1.0
    private var _showBefore = false

    /// Operator preview only: show the picture without the look. Never reaches the recording.
    var showBefore: Bool {
        get { lock.withLock { _showBefore } }
        set { lock.withLock { _showBefore = newValue } }
    }

    func set(_ settings: LookSettings, animated: Bool) {
        let settings = settings.clamped()
        lock.withLock {
            if animated, !current.approximatelyEquals(settings) {
                from = current
                progress = 0
            } else {
                current = settings
                progress = 1
            }
            target = settings
        }
    }

    /// Advances any fade by one frame and returns the look for this frame, and whether the
    /// operator preview wants the "before" picture.
    func next(frameDuration: Double) -> (look: LookSettings, showBefore: Bool) {
        lock.withLock {
            if progress < 1 {
                progress = min(1, progress + frameDuration / Self.fadeDuration)
                current = progress >= 1 ? target : from.interpolated(to: target, progress)
            }
            return (current, _showBefore)
        }
    }

    /// The look on `image`. A neutral look returns `image` itself (no filter at all).
    static func apply(_ image: CIImage, _ look: LookSettings) -> CIImage {
        guard !look.isNeutral else { return image }
        let extent = image.extent
        var out = image
        let e = LookSettings.epsilon
        if abs(look.exposure) >= e {
            out = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: look.exposure])
        }
        if abs(look.warmth) >= e || abs(look.tint) >= e {
            // Software warmth: a colour temperature compensation, not the camera's white balance.
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                // A lower target temperature renders the picture warmer.
                "inputTargetNeutral": CIVector(x: 6500 - 1500 * look.warmth, y: -40 * look.tint),
            ])
        }
        if abs(look.contrast) >= e || abs(look.saturation) >= e {
            // Contrast and saturation on gamma-encoded sRGB values, pivoting at mid grey the way
            // the eye sees it. (In Core Image's linear light the pivot sits so high that even a
            // slight contrast crushes the shadows.)
            var gamma = out.applyingFilter("CILinearToSRGBToneCurve")
            if abs(look.contrast) >= e || look.saturation <= -e {
                gamma = gamma.applyingFilter("CIColorControls", parameters: [
                    kCIInputContrastKey: 1 + look.contrast,
                    kCIInputSaturationKey: 1 + min(look.saturation, 0),
                    kCIInputBrightnessKey: 0,
                ])
            }
            if look.saturation >= e {
                // Vibrance lifts muted colours more than already saturated ones, which spares skin.
                gamma = gamma.applyingFilter("CIVibrance", parameters: ["inputAmount": look.saturation])
            }
            out = gamma.applyingFilter("CISRGBToneCurveToLinear")
        }
        if look.sharpness >= e {
            // Luminance only, small radius, capped at 0.5: detail, not halos.
            out = out.clampedToExtent()
                .applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: look.sharpness * 0.5,
                                                                   kCIInputRadiusKey: 1.5])
        }
        return out.cropped(to: extent)
    }
}

// MARK: - The look the operator edits (main thread)

/// The current camera's look, for the Picture Quality panel and Settings. Every change is saved
/// (per camera, with a global fallback) and handed to the capture queue at once. Main thread only.
final class PictureLook: ObservableObject {
    @Published private(set) var look: CameraLook
    @Published private(set) var cameraID: String?
    /// Operator preview only: the picture without the look. Not saved; never in the recording.
    @Published var showingBefore = false {
        didSet { processor.showBefore = showingBefore }
    }

    private let store: CameraLookStore
    private let processor: LookProcessor
    /// Called after every change (the Signal panel shows the look's name).
    var onChange: ((CameraLook) -> Void)?

    init(processor: LookProcessor, store: CameraLookStore = CameraLookStore(), cameraID: String? = nil) {
        self.processor = processor
        self.store = store
        self.cameraID = cameraID
        look = store.look(for: cameraID)
        processor.set(look.effective, animated: false)
    }

    /// The look on or off (the Look menu's Off, the remote's look-off) (a short fade either way).
    var enabled: Bool {
        get { look.enabled }
        set { update(animated: true) { $0.enabled = newValue } }
    }

    var preset: LookPreset { look.preset }
    /// The Look menu's choice: Off or a preset.
    var choice: LookChoice { LookChoice(look) }

    /// Off, or a preset (which turns the look on). Fades over 0.3 s, also while recording.
    func choose(_ choice: LookChoice) {
        update(animated: true) { $0 = choice.applied(to: $0) }
        if !look.enabled { showingBefore = false }
    }
    var settings: LookSettings { look.settings }

    /// A preset's values (Custom keeps the current ones). Fades over 0.3 s, also while recording.
    func choose(_ preset: LookPreset) {
        update(animated: true) { look in
            look.preset = preset
            if let values = preset.settings { look.settings = values }
        }
    }

    /// Back to Natural, the near-neutral starting point.
    func resetToNatural() {
        choose(.natural)
    }

    /// One slider: applies on the next frame; the preset becomes Custom unless the values match one.
    func set(_ path: WritableKeyPath<LookSettings, Double>, _ value: Double) {
        update(animated: false) { look in
            look.settings[keyPath: path] = value
            look.settings = look.settings.clamped()
            look.preset = LookPreset.matching(look.settings)
        }
    }

    func binding(_ path: WritableKeyPath<LookSettings, Double>) -> Binding<Double> {
        Binding(get: { [weak self] in self?.look.settings[keyPath: path] ?? 0 },
                set: { [weak self] in self?.set(path, $0) })
    }

    /// Another camera was picked (or the same one came back): its own look, or the global one.
    func select(cameraID: String?) {
        guard cameraID != self.cameraID else { return }
        self.cameraID = cameraID
        look = store.look(for: cameraID)
        processor.set(look.effective, animated: false)
        onChange?(look)
    }

    private func update(animated: Bool, _ change: (inout CameraLook) -> Void) {
        var next = look
        change(&next)
        guard next != look else { return }
        look = next
        store.setLook(next, for: cameraID)
        processor.set(next.effective, animated: animated)
        onChange?(next)
    }
}
