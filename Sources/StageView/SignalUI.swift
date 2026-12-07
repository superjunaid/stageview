import SwiftUI

/// The small dot on the camera preview: green when the camera's frames arrive as they should,
/// amber or red when frames have been going missing for a few seconds. Click for the numbers.
struct SignalIndicator: View {
    @ObservedObject var signal: CameraSignalInfo
    @EnvironmentObject var show: ShowController

    var body: some View {
        Button { show.showingSignal = true } label: {
            Circle()
                .fill(signal.level.color)
                .frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(.black.opacity(0.3), lineWidth: 0.5))
                .padding(4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(signal.level == .good ? "Camera signal: good. Click for details." : signal.warnings.first ?? "Camera signal")
        .popover(isPresented: $show.showingSignal, arrowEdge: .top) { SignalPopover(signal: signal) }
    }
}

extension SignalLevel {
    var color: Color {
        switch self {
        case .good: return .green
        case .warning: return .orange
        case .bad: return .red
        }
    }
}

private struct SignalPopover: View {
    @ObservedObject var signal: CameraSignalInfo
    @EnvironmentObject var show: ShowController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Signal").font(.headline)
                Spacer()
                Circle().fill(signal.level.color).frame(width: 9, height: 9)
                Text(signal.level.summary).font(.callout).foregroundStyle(.secondary)
            }
            SignalFactsList(signal: signal, rows: .basic)
            SignalWarningList(signal: signal)
            DisclosureGroup("Advanced") {
                SignalFactsList(signal: signal, showsDevice: false, rows: .advanced)
                    .padding(.top, 6)
            }
            .font(.callout)
            HStack {
                Spacer()
                Button("Camera Settings…") {
                    show.showingSignal = false
                    show.route(.signal)
                    openSettings()
                }
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}

extension SignalLevel {
    var summary: String {
        switch self {
        case .good: return "Good"
        case .warning: return "Frames going missing"
        case .bad: return "Losing many frames"
        }
    }
}

/// The camera, what it sends and the frame counts, as a two-column list. The basic rows are
/// what anyone needs; the advanced ones (formats, timings, encoder) are for diagnosing.
struct SignalFactsList: View {
    enum Rows { case basic, advanced, all }

    @ObservedObject var signal: CameraSignalInfo
    var showsDevice = true
    var rows = Rows.all

    private var basic: Bool { rows != .advanced }
    private var advanced: Bool { rows != .basic }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
            if showsDevice && basic {
                row("Camera", signal.deviceName.map { name in
                    [name, signal.isCaptureCard ? "HDMI capture" : signal.transport].compactMap { $0 }.joined(separator: " · ")
                } ?? "None")
            }
            if advanced { row("Offers", offers) }
            if basic { row("Selected", signal.active?.label ?? "—") }
            if advanced, let pending = signal.pendingChoice {
                row("Next", "\(pending.label) (after recording)")
            }
            if basic { row("Receiving", receiving) }
            if advanced, let recording = signal.recording {
                row("Recording", recordingText(recording))
            }
            if rows == .all { Divider().gridCellUnsizedAxes(.horizontal) }
            if basic { row("Dropped", signal.running ? dropped : "—") }
            if advanced {
                row("Late", signal.running ? "\(signal.lateLast10s) in the last 10 s" : "—")
                row("Processing", processing)
                row("Software look", look)
                row("Web overlays", webOverlays)
                if signal.recording != nil {
                    row("Encoder", signal.encoderSkippedLast10s == 0 && signal.encoderFailures == 0
                        ? "Keeping up"
                        : "\(signal.encoderSkippedLast10s) skipped in 10 s, \(signal.encoderFailures) failed")
                }
            }
        }
        .font(.callout)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).monospacedDigit().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var offers: String {
        guard let biggest = signal.formats.max(by: { $0.area < $1.area }) else { return "—" }
        let count = signal.formats.count
        let fastest = signal.formats.map(\.maxFPS).max() ?? 0
        return count == 1
            ? "Only \(biggest.width)×\(biggest.height) · \(SignalFormat.fps(biggest.maxFPS)) · \(FourCC.describe(biggest.pixelFormat))"
            : "\(count) formats, up to \(biggest.width)×\(biggest.height), up to \(SignalFormat.fps(fastest))"
    }

    private var receiving: String {
        guard signal.running else { return "Camera off" }
        guard let size = signal.received else { return "Waiting for frames" }
        let measured = signal.measuredFPS.map(SignalFormat.fps) ?? "measuring"
        let nominal = signal.nominalFPS.map { " of \(SignalFormat.fps($0))" } ?? ""
        return "\(SignalFormat.size(size)) at \(measured)\(nominal)"
    }

    private var dropped: String {
        let total = signal.framesLast10s + signal.droppedLast10s
        guard signal.droppedLast10s > 0, total > 0 else { return "None in the last 10 s" }
        let percent = Double(signal.droppedLast10s) / Double(total) * 100
        return String(format: "%d in the last 10 s (%.1f%%)", signal.droppedLast10s, percent)
    }

    private var processing: String {
        guard signal.running, let average = signal.processingAverage, let p95 = signal.processingP95 else { return "—" }
        return String(format: "%.1f ms average, %.1f ms at worst (p95)", average * 1000, p95 * 1000)
    }

    /// The look's name and what it adds per frame, measured (with minus without) about once a second.
    private var look: String {
        guard let name = signal.lookName else { return "Off" }
        guard signal.running else { return name }
        guard let cost = signal.lookCost else { return "\(name), measuring" }
        return String(format: "%@, adds %.1f ms per frame", name, cost * 1000)
    }

    /// What the camera's web overlays add per frame (with minus without, about once a second),
    /// and what capturing the pages costs (snapshots, taken off the capture queue).
    private var webOverlays: String {
        guard let capture = signal.overlayCapture else { return "Off" }
        guard signal.running else { return capture }
        guard let cost = signal.overlayCost else { return "\(capture); compositing measuring" }
        return String(format: "%@; compositing adds %.1f ms per frame", capture, cost * 1000)
    }

    private func recordingText(_ sizes: RecordingSizes) -> String {
        var parts = ["Program \(SignalFormat.size(sizes.program))"]
        if let clean = sizes.clean { parts.append("clean \(SignalFormat.size(clean))") }
        if let iso = sizes.isoCamera { parts.append("ISO \(SignalFormat.size(iso))") }
        return parts.joined(separator: ", ")
    }
}

/// Plain-language warnings, plus the HDMI help line that can't be detected automatically.
struct SignalWarningList: View {
    @ObservedObject var signal: CameraSignalInfo

    var body: some View {
        if !signal.warnings.isEmpty || signal.isCaptureCard {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(signal.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
                if signal.isCaptureCard {
                    Label("If the camera's info display (focus box, battery, settings) shows in the picture, turn off the HDMI info display on the camera. StageView can't tell it's there.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Settings → Camera: warnings when there are any, and under Advanced the frame rate target,
/// the format (automatic or picked by hand, remembered per camera) and the full signal report.
struct SignalSettingsSection: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var show: ShowController
    @ObservedObject var signal: CameraSignalInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SignalWarningList(signal: signal)
            DisclosureGroup("Advanced: frame rate, format and signal", isExpanded: $show.cameraAdvancedExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsRow("Frame rate") {
                        Picker("Frame rate", selection: $camera.frameRateTarget) {
                            ForEach(FrameRateTarget.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden()
                        .help("StageView picks the sharpest format the camera can send at this rate.")
                    }
                    let formats = camera.selectedFormats
                    SettingsRow("Camera format") {
                        Picker("Camera format", selection: Binding(get: { tag(camera.formatOverride) },
                                                                   set: { camera.setFormatOverride(choice(for: $0, in: formats)) })) {
                            Text(camera.automaticFormat.map { "Automatic (\($0.label))" } ?? "Automatic").tag("auto")
                            if !formats.isEmpty { Divider() }
                            ForEach(formats) { option in
                                ForEach(option.menuRates, id: \.self) { fps in
                                    let entry = FormatChoice(option, fps: fps)
                                    Text(entry.label).tag(tag(entry))
                                }
                            }
                        }
                        .labelsHidden()
                        .disabled(signal.isTestSource || formats.isEmpty)
                    }
                    SettingsFooter(camera.isRecording
                         ? "The format can't change during a recording. A new choice applies when the recording stops."
                         : "Automatic picks the highest resolution at the frame rate above. A format picked here is kept for this camera.")
                    DisclosureGroup("Formats the camera offers (\(formats.count))") {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(formats) { option in
                                Text("\(option.width)×\(option.height) · \(FourCC.describe(option.pixelFormat)) ('\(option.fourCC)') · "
                                     + option.frameRates.map { range in
                                         range.min == range.max ? SignalFormat.fps(range.max)
                                             : "\(SignalFormat.fps(range.min))–\(SignalFormat.fps(range.max))"
                                     }.joined(separator: ", "))
                                    .monospacedDigit()
                                    .textSelection(.enabled)
                            }
                        }
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    SignalFactsList(signal: signal)
                    if let id = signal.uniqueID {
                        SettingsRow("Device") {
                            Text([signal.model, signal.manufacturer, id].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if !signal.running {
                        SettingsFooter("Live numbers show while the camera preview is on screen.")
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func tag(_ choice: FormatChoice?) -> String {
        guard let choice else { return "auto" }
        return "\(choice.optionID)@\(String(format: "%.2f", choice.fps))"
    }

    private func choice(for tag: String, in formats: [CameraFormatOption]) -> FormatChoice? {
        for option in formats {
            for fps in option.menuRates where self.tag(FormatChoice(option, fps: fps)) == tag {
                return FormatChoice(option, fps: fps)
            }
        }
        return nil
    }
}
