import AppKit

/// How a finished video sounds and looks: the one preset StageView and PodGlue share
/// (`GET /v1/finishing-preset`), so a video finished in either comes out the same. StageView's
/// own values (`builtIn`) are used when signed out, or when there's no usable preset yet.
struct FinishingPreset: Codable, Equatable {
    struct Loudness: Codable, Equatable {
        /// For YouTube and social, in LUFS.
        var targetLufs: Double
        /// Peaks stay under this, in dBTP.
        var truePeakDb: Double
        /// The quieter target for podcast audio.
        var podcastAudioLufs: Double
    }

    struct HighPass: Codable, Equatable {
        var cutoffHz: Double
    }

    struct Captions: Codable, Equatable {
        struct Font: Codable, Equatable {
            var weight: String
            var sizePx: Double
        }
        struct Outline: Codable, Equatable {
            var color: String
        }
        struct Shadow: Codable, Equatable {
            var color: String
            var opacity: Double
            var blurPx: Double
        }
        var wordsPerChunk: Int
        /// A caption also ends at a pause longer than this.
        var breakOnPauseSeconds: Double
        /// And stays this long after its last word.
        var holdAfterSeconds: Double
        var font: Font
        var color: String
        var outline: Outline
        var shadow: Shadow
        var maxWidthPx: Double
        var maxLines: Int
    }

    struct Vertical: Codable, Equatable {
        var aspect: String
        var widthPx: Double
        var heightPx: Double
        var framing: String
        /// The middle of the captions, from the top of the picture.
        var captionCenterYPx: Double
    }

    var version: Int
    var loudness: Loudness
    var highPass: HighPass
    var captions: Captions
    var vertical: Vertical

    static let builtIn = FinishingPreset(
        version: 1,
        loudness: .init(targetLufs: -14, truePeakDb: -1.5, podcastAudioLufs: -16),
        highPass: .init(cutoffHz: 80),
        captions: .init(wordsPerChunk: 3, breakOnPauseSeconds: 0.4, holdAfterSeconds: 0.25,
                        font: .init(weight: "heavy", sizePx: 76), color: "#FFFFFF", outline: .init(color: "#000000"),
                        shadow: .init(color: "#000000", opacity: 0.6, blurPx: 10), maxWidthPx: 960, maxLines: 2),
        vertical: .init(aspect: "9:16", widthPx: 1080, heightPx: 1920, framing: "face_centered", captionCenterYPx: 1480))

    enum Reading: Equatable {
        case usable(FinishingPreset)
        /// Not a preset, or with a value Finishing can't use.
        case invalid
    }

    /// Checks what PodGlue sent (or what was kept from last time). PodGlue numbers the preset again
    /// whenever a value changes, so any version is used as long as every value is one Finishing can
    /// work with: that's how a change reaches StageView without a new release. A preset with
    /// another shape doesn't decode, and isn't used.
    static func read(_ data: Data) -> Reading {
        guard let preset = try? JSONDecoder().decode(FinishingPreset.self, from: data),
              preset.version >= 1, preset.isUsable else { return .invalid }
        return .usable(preset)
    }

    /// Every value within what Finishing can do sensibly. One bad value drops the whole preset.
    var isUsable: Bool {
        (-30 ... -8).contains(loudness.targetLufs) && (-30 ... -8).contains(loudness.podcastAudioLufs)
            && (-9 ... -0.1).contains(loudness.truePeakDb)
            && (20...200).contains(highPass.cutoffHz)
            && (1...10).contains(captions.wordsPerChunk)
            && (0.1...3).contains(captions.breakOnPauseSeconds) && (0...3).contains(captions.holdAfterSeconds)
            && captions.font.weight == "heavy" && (24...160).contains(captions.font.sizePx)
            && [captions.color, captions.outline.color, captions.shadow.color].allSatisfy { Self.color($0) != nil }
            && (0...1).contains(captions.shadow.opacity) && (0...60).contains(captions.shadow.blurPx)
            && (200...1080).contains(captions.maxWidthPx) && (1...4).contains(captions.maxLines)
            // The one shape and framing Finishing draws.
            && vertical.aspect == "9:16" && vertical.framing == "face_centered"
            && vertical.widthPx == VerticalFrame.size.width && vertical.heightPx == VerticalFrame.size.height
            && (200...1800).contains(vertical.captionCenterYPx)
    }

    /// "#RRGGBB" as a colour, or nil when it isn't one.
    static func color(_ hex: String) -> NSColor? {
        guard hex.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil,
              let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    struct LoudnessOption: Identifiable, Equatable {
        /// LUFS.
        let id: Double
        let label: String
    }

    /// What Settings offers: the preset's two targets, and the one already picked if it's neither.
    func loudnessOptions(chosen: Double?) -> [LoudnessOption] {
        func label(_ lufs: Double, _ what: String) -> LoudnessOption {
            LoudnessOption(id: lufs, label: "\(lufs.formatted(.number.locale(Locale(identifier: "en_US")))) LUFS (\(what))")
        }
        var options = [label(loudness.targetLufs, "YouTube and social")]
        if loudness.podcastAudioLufs != loudness.targetLufs { options.append(label(loudness.podcastAudioLufs, "podcast")) }
        if let chosen, !options.contains(where: { $0.id == chosen }) { options.append(label(chosen, "your choice")) }
        return options
    }
}

extension PodGlueStudio {
    static let presetKey = "finishingPreset"

    /// Uses the last good preset straight away and asks PodGlue for the current one. Only while
    /// signed in. A preset that can't be used never replaces a good one.
    @discardableResult
    func loadFinishingPreset() -> Task<Void, Never>? {
        guard let api, isSignedIn else { return nil }
        if let kept = defaults.data(forKey: Self.presetKey), case .usable(let preset) = FinishingPreset.read(kept) {
            scripts?.finishingPreset = preset
        }
        return Task { @MainActor [weak self] in
            // Offline, say: carry on with what's there.
            guard let data = try? await api.finishingPreset(), let self, isSignedIn else { return }
            switch FinishingPreset.read(data) {
            case .usable(let preset):
                defaults.set(data, forKey: Self.presetKey)
                if scripts?.finishingPreset != preset { scripts?.finishingPreset = preset }
            case .invalid:
                NSLog("StageView: PodGlue's finishing preset has a value that can't be used; keeping the last good one")
            }
        }
    }

    /// Back to StageView's own values.
    func forgetFinishingPreset() {
        defaults.removeObject(forKey: Self.presetKey)
        if let scripts, scripts.finishingPreset != .builtIn { scripts.finishingPreset = .builtIn }
    }
}
