import SwiftUI

// Picture Quality: the software look's controls. Their one home is Settings → Camera; the
// button by the signal dot on the camera preview opens it there.
// Everything here is labelled as a software look: it changes StageView's picture, not the
// camera's own exposure or white balance.

/// The sliders, one per look value, with what each does in plain words.
struct LookSliderSpec: Identifiable {
    let id: String
    let label: String
    let path: WritableKeyPath<LookSettings, Double>
    let range: ClosedRange<Double>
    let help: String
    let format: (Double) -> String

    static let all: [LookSliderSpec] = [
        LookSliderSpec(id: "exposure", label: "Exposure", path: \.exposure, range: LookSettings.exposureRange,
                       help: "Brighter or darker picture, in stops. Software only: the camera's exposure doesn't change.",
                       format: { String(format: "%+.2f EV", $0) }),
        LookSliderSpec(id: "contrast", label: "Contrast", path: \.contrast, range: LookSettings.contrastRange,
                       help: "Flatter or punchier.", format: percent),
        LookSliderSpec(id: "saturation", label: "Saturation", path: \.saturation, range: LookSettings.saturationRange,
                       help: "Greyer or richer colour. Richer uses vibrance, which spares skin tones.", format: percent),
        LookSliderSpec(id: "warmth", label: "Software warmth", path: \.warmth, range: LookSettings.warmthRange,
                       help: "Cooler or warmer, as a software colour temperature compensation. The camera's white balance doesn't change.",
                       format: percent),
        LookSliderSpec(id: "tint", label: "Tint", path: \.tint, range: LookSettings.tintRange,
                       help: "Towards green or magenta.", format: percent),
        LookSliderSpec(id: "sharpness", label: "Sharpening", path: \.sharpness, range: LookSettings.sharpnessRange,
                       help: "Mild detail on edges, capped to avoid halos. It can't add detail the camera didn't send.",
                       format: { String(format: "%.0f%%", $0 * 100) }),
    ]

    private static func percent(_ value: Double) -> String {
        String(format: "%+.0f", value * 100)
    }
}

/// The Look menu: Off, or one of the presets. "Off" replaces the separate on/off switch of
/// 0.16 ("Apply a look"); it's stored the same way (the camera's look with `enabled` false,
/// keeping its preset and values), so nothing needs converting and an older StageView reads it.
enum LookChoice: Hashable, Identifiable {
    case off
    case preset(LookPreset)

    static let all: [LookChoice] = [.off] + LookPreset.allCases.map(LookChoice.preset)

    var id: String {
        switch self {
        case .off: return "off"
        case .preset(let preset): return preset.rawValue
        }
    }

    var label: String {
        switch self {
        case .off: return "Off"
        case .preset(let preset): return preset.label
        }
    }

    /// What a stored look shows as.
    init(_ look: CameraLook) {
        self = look.enabled ? .preset(look.preset) : .off
    }

    /// The stored look after picking this. Off keeps the preset and values for next time;
    /// a preset turns the look on with its values (Custom keeps the current ones).
    func applied(to look: CameraLook) -> CameraLook {
        var next = look
        switch self {
        case .off:
            next.enabled = false
        case .preset(let preset):
            next.enabled = true
            next.preset = preset
            if let values = preset.settings { next.settings = values }
        }
        return next
    }
}

/// Look menu, sliders (under Adjust), Reset and Before: Settings → Camera → Picture Quality.
struct PictureQualityControls: View {
    @ObservedObject var look: PictureLook
    @ObservedObject var signal: CameraSignalInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsRow("Look") {
                Picker("Look", selection: Binding(get: { look.choice }, set: { look.choose($0) })) {
                    ForEach(LookChoice.all) { choice in
                        Text(choice.label).tag(choice)
                        if choice == .off { Divider() }
                    }
                }
                .labelsHidden()
                .help("Off by default. Changes the picture StageView shows and records in the program file. The camera itself isn't changed.")
            }
            DisclosureGroup("Adjust") {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                    ForEach(LookSliderSpec.all) { spec in
                        GridRow {
                            Text(spec.label)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Slider(value: look.binding(spec.path), in: spec.range)
                                .controlSize(.small)
                                .frame(minWidth: 140)
                            Text(spec.format(look.settings[keyPath: spec.path]))
                                .monospacedDigit()
                                .font(.caption)
                                .frame(width: 58, alignment: .trailing)
                        }
                        .help(spec.help)
                    }
                }
                .font(.callout)
                .padding(.top, 6)
            }
            .disabled(!look.enabled)
            HStack {
                Button("Reset to Natural") { look.resetToNatural() }
                    .disabled(!look.enabled)
                    .help("Natural is the near-neutral starting point. Pick Off for the untouched picture.")
                Spacer()
                LookBeforeToggle(look: look)
            }
            if look.showingBefore {
                SettingsFooter("Showing before in your preview only. The recording still has the look.")
            }
        }
    }
}

/// Before: the picture without the look, in your preview only. In Settings and on the preview.
struct LookBeforeToggle: View {
    @ObservedObject var look: PictureLook
    var compact = false

    var body: some View {
        Toggle(isOn: $look.showingBefore) {
            if compact {
                Text("Before").font(.caption.weight(.semibold))
            } else {
                Label("Before", systemImage: "rectangle.split.2x1")
            }
        }
        .toggleStyle(.button)
        .disabled(!look.enabled)
        .help("Shows the picture without the look in your preview only. The recording and the prompter keep the look.")
    }
}

/// The small button beside the signal dot: lit when a look is on. Opens Settings → Camera at
/// Picture Quality (its one home). While a look is on, Before sits beside it for a quick check.
struct PictureQualityButton: View {
    /// Where the button goes (tested).
    static let route = SettingsRoute.pictureQuality

    @ObservedObject var look: PictureLook
    @EnvironmentObject var show: ShowController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 4) {
            Button {
                show.route(Self.route)
                openSettings()
            } label: {
                Image(systemName: "camera.filters")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(look.enabled ? Color.yellow : Color.white.opacity(0.7))
                    .padding(2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(look.enabled ? "Picture Quality: \(look.preset.label) look. Click for Settings." : "Picture Quality: off. Click for Settings.")
            if look.enabled {
                LookBeforeToggle(look: look, compact: true)
                    .controlSize(.mini)
            }
        }
    }
}

/// Settings → Camera → Picture Quality, for the current camera.
struct PictureQualitySettingsSection: View {
    @ObservedObject var look: PictureLook
    @ObservedObject var signal: CameraSignalInfo

    var body: some View {
        SettingsSection("Picture Quality") {
            PictureQualityControls(look: look, signal: signal)
            SettingsFooter("A software look: your preview and the program recording show it; clean and ISO files stay untouched. "
                           + "Saved for \(signal.deviceName ?? "this camera"); a new camera starts from the last look.")
        }
        // Before is a quick check: it doesn't stay on once Settings is closed.
        .onDisappear { look.showingBefore = false }
    }
}

/// On the operator's preview while Before is held, so nobody mistakes it for the recording.
struct LookBeforeBadge: View {
    @ObservedObject var look: PictureLook

    var body: some View {
        if look.showingBefore && look.enabled {
            Text("BEFORE · preview only")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(8)
                .allowsHitTesting(false)
        }
    }
}
