import SwiftUI
import UniformTypeIdentifiers

/// The operator's window, set up for one job at a time (the mode in the toolbar): recording
/// from scripts, presenting slides, or running the backdrop. The library on the left, the
/// monitors and the control deck underneath show only what that job needs.
/// Setup lives in Settings; the toolbar's screens chip shows where things are and holds the
/// prompter's live switches.
struct ControlView: View {
    @EnvironmentObject var show: ShowController
    @EnvironmentObject var camera: CameraController

    var body: some View {
        HSplitView {
            LibraryPanel()
                .frame(minWidth: 240, idealWidth: 300, maxWidth: 380)
            VStack(spacing: 16) {
                Monitors()
                ControlDeck()
            }
            .padding(16)
            .frame(minWidth: 720)
            // Record and Present need the camera and microphone whichever monitor tab is showing
            // (the Script and Slides tabs come first since 0.17, so the preview isn't always on screen).
            .background { if show.mode.keepsCameraOn { CameraKeepAlive() } }
        }
        .fileImporter(isPresented: $show.importing,
                      allowedContentTypes: [.image, .audiovisualContent, .folder],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { show.add(urls) }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $show.mode) {
                    ForEach(ShowController.Mode.allCases, id: \.self) { mode in
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleAndIcon)
                .help("Record from scripts, present slides, or run the backdrop")
            }
            // Push the screens chip to the right edge, away from the modes in the middle.
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                ScreensMenu()
            }
        }
        .modifier(CleanupSheetHost())
        .modifier(TrailerSheetHost())
        .modifier(EpisodeVideoQuestionHost())
        .modifier(PodGlueScriptSheetHost())
    }
}

// MARK: - Library

private struct LibraryPanel: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        Group {
            switch show.mode {
            case .record: ScriptsPanel()
            case .present: SlidesPanel()
            case .backdrop:
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "photo.on.rectangle")
                        Text("Backgrounds")
                        Text("\(show.items.count)").foregroundStyle(.secondary)
                        Spacer()
                        Button { show.importing = true } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless)
                            .help("Add images or videos")
                    }
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    Divider()
                    backgrounds
                }
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var backgrounds: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 14) {
                    ForEach(show.items) { item in
                        MediaTile(item: item)
                    }
                }
                .padding(14)
            }
            .overlay {
                if show.items.isEmpty {
                    ContentUnavailableView {
                        Label("No Backgrounds", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Drop backgrounds here: images, videos or whole folders.")
                    } actions: {
                        Button("Add Backgrounds…") { show.importing = true }
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            show.add(urls)
            return !urls.isEmpty
        }
    }
}

private struct MediaTile: View {
    @EnvironmentObject var show: ShowController
    let item: MediaItem

    private var isLive: Bool { show.live?.id == item.id }
    private var isSelected: Bool { show.selection == item.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let thumbnail = show.thumbnails[item.id] {
                        Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isLive ? Color.red : isSelected ? Color.accentColor : Color.white.opacity(0.08),
                                      lineWidth: isLive || isSelected ? 3 : 1)
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        if isLive { Badge(text: "LIVE", color: .red) }
                        if item.kind == .video {
                            Image(systemName: "film")
                                .font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .padding(6)
                }

            Text(show.displayName(item))
                .font(.caption)
                .foregroundStyle(isSelected || isLive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { show.goLive(item) }
        .onTapGesture { show.selection = item.id }
        .contextMenu {
            Button("Go Live") { show.goLive(item) }
            if isLive { BackdropMenuItems(show: show) }
            Divider()
            Button("Rename…") { show.askToRename(item) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Divider()
            Button("Move Earlier") { show.move(item.id, by: -1) }
            Button("Move Later") { show.move(item.id, by: 1) }
            Divider()
            Button("Remove from Library", role: .destructive) { show.remove(ids: [item.id]) }
        }
        .help(show.displayName(item))
    }
}

// MARK: - Monitors

private struct Monitors: View {
    @EnvironmentObject var show: ShowController
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        // The backdrop monitor only shows in Backdrop mode; Record and Present give the whole
        // area to the camera, script or slides (the toolbar chip still says what's on the backdrop).
        // In Backdrop mode: side by side or stacked, whichever gives the bigger picture.
        GeometryReader { geo in
            let header: CGFloat = 30
            let spacing: CGFloat = 16
            let aspect = show.outputAspect
            if show.mode != .backdrop {
                let single = max(min(geo.size.width, (geo.size.height - header) * aspect), 0)
                cameraMonitor.frame(width: single)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
            let sideBySide = min((geo.size.width - spacing) / 2, (geo.size.height - header) * aspect)
            let stacked = min(geo.size.width, ((geo.size.height - spacing) / 2 - header) * aspect)
            let width = max(max(sideBySide, stacked), 0)
            let layout = sideBySide >= stacked
                ? AnyLayout(HStackLayout(alignment: .top, spacing: spacing))
                : AnyLayout(VStackLayout(spacing: spacing))
            layout {
                cameraMonitor.frame(width: width)
                liveMonitor.frame(width: width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var cameraMonitor: some View {
        Monitor(border: show.monitorMode == .program ? (camera.isRecording ? .red : .blue)
                    : show.monitorMode == .script ? (scripts.running ? .yellow : .clear)
                    : (show.selection == nil ? .clear : .accentColor)) {
            Picker("Preview", selection: $show.monitorMode) {
                ForEach(show.mode.monitorModes, id: \.self) { mode in
                    switch mode {
                    case .program: Text("Camera").tag(mode)
                    case .next: Text("Next").tag(mode)
                    case .script: Text("Script").tag(mode)
                    case .slides: Text("Slides").tag(mode)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if camera.isRecording && show.monitorMode != .next {
                Badge(text: camera.isPaused ? "PAUSED" : "REC", color: camera.isPaused ? .orange : .red)
            }
            if show.monitorMode == .program && show.overlayVisible && show.overlayTarget == .camera {
                Badge(text: "LOWER THIRD", color: .orange)
            }
            if show.monitorMode == .program {
                WebOverlayBadge(overlays: show.webOverlays, surface: .program)
            }
            Spacer()
            Text(show.monitorMode == .program ? camera.selectedName
                 : show.monitorMode == .script ? scripts.selected?.title ?? scripts.script?.title ?? "No script"
                 : show.monitorMode == .slides ? show.presentation?.title ?? "No slides"
                 : show.selectedItem.map(show.displayName) ?? "Nothing selected")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        } content: {
            switch show.monitorMode {
            case .program:
                CameraFeed()
            case .script:
                if let script = scripts.script {
                    PrompterScriptView(script: script, cursor: scripts.cursor, textScale: scripts.textSize,
                                       margin: scripts.textMargin)
                } else {
                    Color.black.overlay {
                        Text("Pick a script on the left").foregroundStyle(.secondary)
                    }
                }
            case .slides:
                if let deck = show.presentation {
                    PresentationPrompterView(presentation: deck, slide: show.slide, textScale: scripts.textSize)
                } else {
                    Color.black.overlay {
                        Text("Open a Keynote, PowerPoint or PDF file on the left").foregroundStyle(.secondary)
                    }
                }
            case .next:
                MediaCanvas(item: show.selectedItem, image: show.previewImage,
                            player: show.previewPlayer, fill: show.fill)
            }
        }
    }

    private var liveMonitor: some View {
        let onAir = show.live != nil && !show.blackout && !show.backdropOff
        return Monitor(border: onAir ? .red : .clear) {
            Text("Backdrop").font(.headline)
            if onAir { Badge(text: "ON AIR", color: .red) }
            if show.blackout { Badge(text: "BLACKOUT", color: .gray) }
            if show.backdropOff { Badge(text: "SCREEN OFF", color: .gray) }
            if show.overlayVisible && show.overlayTarget == .backdrop { Badge(text: "LOWER THIRD", color: .orange) }
            if !show.blackout && !show.backdropOff { WebOverlayBadge(overlays: show.webOverlays, surface: .backdrop) }
            Spacer()
            Text(show.live.map(show.displayName) ?? "Nothing live")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        } content: {
            OutputView()
                .contextMenu { BackdropMenuItems(show: show) }
                .help(show.backdropOff ? "The backdrop screen is off (None in Settings → Screens, or ⇧⌘O)" : "Right-click to blackout or clear")
        }
    }
}

private struct Monitor<Header: View, Content: View>: View {
    @EnvironmentObject var show: ShowController
    let border: Color
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) { header() }
                .frame(height: 22)
            content()
                .aspectRatio(show.outputAspect, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(border == .clear ? Color.white.opacity(0.1) : border, lineWidth: 2)
                }
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        }
    }
}

// MARK: - Control deck

/// The controls for the current mode, with that mode's main action standing out: Record when
/// recording, the slide buttons when presenting, Go Live when running the backdrop.
private struct ControlDeck: View {
    @EnvironmentObject var show: ShowController
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        VStack(spacing: 0) {
            switch show.mode {
            case .record:
                if scripts.script != nil {
                    ScriptDeckRow()
                    Divider()
                }
                HStack(spacing: 10) {
                    LowerThirdButton()
                    WebOverlaysButton(overlays: show.webOverlays)
                    if show.canTogglePrompter {
                        Button { show.prompterOn.toggle() } label: {
                            Label(show.prompterToggleTitle, systemImage: show.prompterOn ? "text.alignleft" : "rectangle.slash")
                        }
                        .help("Show or hide the prompter on its screen (⌃⌘P, from any app)")
                    }
                    Spacer(minLength: 12)
                    RecordControl(primary: true)
                }
                .controlSize(.large)
                .padding(12)
            case .present:
                slidesRow
            case .backdrop:
                backdropRow
                if show.live?.kind == .video {
                    Divider()
                    VideoTransport()
                }
            }
            if let saved = camera.savedRecording {
                Divider()
                RecordingSavedRow(url: saved.url, duration: saved.duration)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.08)))
    }

    private var slidesRow: some View {
        HStack(spacing: 10) {
            Button { show.stepSlide(-1) } label: { Image(systemName: "chevron.left").frame(width: 20) }
                .help("Previous slide (←)")
                .disabled(show.presentation == nil || show.slide == 0)
            Button { show.stepSlide(1) } label: {
                Label("Next Slide", systemImage: "chevron.right").bold().frame(minWidth: 110)
            }
            .buttonStyle(.borderedProminent)
            .help("Next slide (→, or a clicker)")
            .disabled(show.presentation.map { show.slide >= $0.count - 1 } ?? true)
            if let deck = show.presentation {
                Text("Slide \(show.slide + 1) of \(deck.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Divider().frame(height: 22)
            ShareSlidesButton()
            LowerThirdButton()
            Spacer(minLength: 12)
            RecordControl(primary: false)
        }
        .controlSize(.large)
        .padding(12)
    }

    private var backdropRow: some View {
        HStack(spacing: 10) {
            Button { show.step(-1) } label: { Image(systemName: "backward.fill") }
                .help("Previous background (←)")
                .disabled(show.items.isEmpty)

            Button { show.goLiveSelected() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                    Text("Go Live").bold()
                    if let next = show.selectedItem, next.id != show.live?.id {
                        Text(show.displayName(next))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 140)
                            .opacity(0.8)
                    }
                }
                .frame(minWidth: 100)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("Put the selected background on the screen (Return)")
            .disabled(show.selection == nil || show.selection == show.live?.id)

            Button { show.step(1) } label: { Image(systemName: "forward.fill") }
                .help("Next background (→)")
                .disabled(show.items.isEmpty)

            Divider().frame(height: 22)

            Button { show.perform(.blackout(.toggle)) } label: {
                Label("Blackout", systemImage: show.blackout ? "eye" : "eye.slash")
            }
            .tint(show.blackout ? .orange : nil)
            .buttonStyle(.bordered)
            .fixedSize()
            .help(show.blackout ? "Blackout is on. Click to bring the backdrop back (B)" : "Blank the backdrop without losing what's live (B)")

            LowerThirdButton()

            Spacer(minLength: 12)

            RecordControl(primary: false)
        }
        .controlSize(.large)
        .padding(12)
    }
}

private struct RecordControl: View {
    @EnvironmentObject var camera: CameraController
    /// The mode's main button: big and red. Elsewhere it stays quieter until recording.
    var primary = true

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .trailing, spacing: 3) {
                if let clock = camera.clock {
                    TimelineView(.periodic(from: clock.started, by: 1)) { context in
                        Group {
                            if clock.isPaused {
                                Text("PAUSED \(RecordingClock.format(clock.pausedFor(at: context.date)))  ·  \(RecordingClock.format(clock.elapsed(at: context.date)))")
                            } else {
                                Text(RecordingClock.format(clock.elapsed(at: context.date)))
                            }
                        }
                        .font(.body.monospacedDigit().bold())
                        .foregroundStyle(clock.isPaused ? .orange : .red)
                        .help(clock.isPaused ? "Paused for this long · recorded so far" : "Recorded so far")
                    }
                } else {
                    DevicePickers()
                }
                AtemRecordingNote(switcher: camera.atem)
                LevelMeter(level: camera.audioLevel).frame(width: 150, height: 5)
            }

            if camera.isRecording {
                Button { camera.togglePause() } label: {
                    Label(camera.isPaused ? "Resume" : "Pause", systemImage: camera.isPaused ? "record.circle" : "pause.fill")
                        .frame(minWidth: 70)
                }
                .buttonStyle(.borderedProminent)
                .tint(camera.isPaused ? .red : .orange)
                .help(camera.isPaused ? "Carry on recording into the same file (⌥⌘R)"
                      : "Pause the recording; the camera stays live and Resume carries on in the same file (⌥⌘R)")
            }

            Button { camera.toggleRecording() } label: {
                Group {
                    if let count = camera.countdown {
                        Label("Cancel \(count)", systemImage: "xmark")
                    } else if camera.isRecording {
                        Label("Stop", systemImage: "stop.fill")
                    } else {
                        Label("Record", systemImage: "record.circle")
                    }
                }
                .frame(minWidth: 70)
            }
            .buttonStyle(.borderedProminent)
            .tint(camera.countdown != nil ? .orange : camera.isRecording || primary ? .red : Color(white: 0.35))
            .help("Record the camera and microphone (⌘R)")
        }
    }

}

/// Which camera and microphone record, read-only by the Record button, with the camera's health
/// dot: "Canon EOS R6 · 1080p30 · Mic: Shure MV7". Click it to change them in Settings → Camera.
/// (Still called DevicePickers, its name from when it held two menus, so RecordControl is unchanged.)
private struct DevicePickers: View {
    @EnvironmentObject var camera: CameraController

    var body: some View {
        DeviceStatusButton(signal: camera.signal)
    }
}

private struct DeviceStatusButton: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var show: ShowController
    @ObservedObject var signal: CameraSignalInfo
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button {
            show.route(.devices)
            openSettings()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(signal.running ? signal.level.color : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                Text(DeviceStatus.text(camera: camera.selectedName, format: signal.active, microphone: camera.microphoneName))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 300, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .help("Camera and microphone. Click to change them in Settings → Camera.")
    }
}

/// The device status line's words (pure, tested).
enum DeviceStatus {
    static func text(camera: String, format: FormatChoice?, microphone: String) -> String {
        var parts = [camera]
        if let format { parts.append(shortFormat(width: format.width, height: format.height, fps: format.fps)) }
        parts.append("Mic: " + microphone)
        return parts.joined(separator: " · ")
    }

    /// "1080p30", "720p23.50" (29.97 shows as 30, like the Signal panel); sizes without a common name as "1280×960 30".
    static func shortFormat(width: Int, height: Int, fps: Double) -> String {
        let rate = abs(fps - fps.rounded()) < 0.05 ? "\(Int(fps.rounded()))" : String(format: "%.2f", fps)
        let named = [480, 720, 1080, 1440, 2160].contains(height) && abs(Double(width) / Double(height) - 16.0 / 9) < 0.02
        return named ? "\(height)p\(rate)" : "\(width)×\(height) \(rate)"
    }
}

/// Blackout and Clear, for right-clicking the backdrop monitor or the live background.
private struct BackdropMenuItems: View {
    @ObservedObject var show: ShowController

    var body: some View {
        Button(show.blackout ? "End Blackout  (B)" : "Blackout  (B)") { show.perform(.blackout(.toggle)) }
        Button("Clear Backdrop  (⌘⌫)") { show.perform(.clear) }
            .disabled(show.live == nil)
    }
}

private struct LevelMeter: View {
    let level: Double

    var body: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.25))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule()
                        .fill(level > 0.9 ? Color.red : level > 0.7 ? .yellow : .green)
                        .frame(width: geo.size.width * level)
                }
            }
            .animation(.linear(duration: 0.1), value: level)
    }
}

private struct BackdropSpeedPicker: View {
    @ObservedObject var show: ShowController

    var body: some View {
        Picker("Video speed", selection: $show.videoSpeed) {
            ForEach(BackdropSpeed.choices, id: \.self) { Text(BackdropSpeed.label($0)).tag($0) }
        }
    }
}

private struct VideoTransport: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        HStack(spacing: 12) {
            Button { show.togglePlay() } label: {
                Image(systemName: show.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .help("Play / pause (Space)")
            Button { show.restart() } label: { Image(systemName: "backward.end.fill") }
                .help("Restart (R)")
            Text(timecode(show.currentTime)).monospacedDigit().foregroundStyle(.secondary)
            Slider(value: Binding(get: { show.currentTime }, set: { show.seek(to: $0) }),
                   in: 0...max(show.duration, 0.1)) { editing in
                show.scrubbing = editing
            }
            Text(timecode(show.duration)).monospacedDigit().foregroundStyle(.secondary)
            Menu {
                BackdropSpeedPicker(show: show).pickerStyle(.inline)
            } label: {
                Text(BackdropSpeed.label(show.videoSpeed)).monospacedDigit()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Video speed")
            Toggle(isOn: $show.loopVideo) { Image(systemName: "repeat") }
                .help("Loop video")
            Toggle(isOn: $show.muted) {
                Image(systemName: show.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .help(show.muted ? "Video sound is off. Click to turn it on." : "Video sound is on. Click to mute it.")
        }
        .toggleStyle(.button)
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func timecode(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? seconds : 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Opens the slide-only window to pick in Zoom's Share Screen.
private struct ShareSlidesButton: View {
    @EnvironmentObject var show: ShowController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { openWindow(id: "slides") } label: { Label("Slides Window", systemImage: "rectangle.on.rectangle.angled") }
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(show.presentation == nil)
            .help("Opens the slides in their own window. In Zoom, Share Screen and pick the StageView Slides window.")
    }
}

/// Lower third (or centered title): one button in the deck. Click it to write and show the
/// text; it turns orange while the text is on. T shows and hides it.
private struct LowerThirdButton: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        Button { show.showingLowerThird = true } label: {
            Label("Lower Third", systemImage: "textformat")
        }
        .buttonStyle(.bordered)
        .tint(show.overlayVisible ? .orange : nil)
        .fixedSize()
        .help("Your name and title on the camera or the backdrop (T shows and hides it)")
        .popover(isPresented: $show.showingLowerThird, arrowEdge: .top) { LowerThirdPanel() }
    }
}

private struct LowerThirdPanel: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lower third").font(.headline)
            TextField("Title (your name)", text: $show.overlayTitle)
            TextField("Subtitle (optional)", text: $show.overlaySubtitle)
            HStack {
                Text("Show on").frame(width: 70, alignment: .leading)
                Picker("Show on", selection: $show.overlayTarget) {
                    Text("Camera").tag(OverlayTarget.camera)
                    Text("Backdrop").tag(OverlayTarget.backdrop)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("Camera: on the recorded picture. Backdrop: on the screen behind you.")
            }
            HStack {
                Text("Style").frame(width: 70, alignment: .leading)
                Picker("Style", selection: $show.overlayStyle) {
                    Text("Lower third").tag(OverlayStyle.lowerThird)
                    Text("Centered").tag(OverlayStyle.centered)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            HStack {
                Spacer()
                Button(show.overlayVisible ? "Hide Lower Third" : "Show Lower Third") { show.overlayVisible.toggle() }
                    .buttonStyle(.borderedProminent)
                    .tint(show.overlayVisible ? .orange : .accentColor)
                    .keyboardShortcut(.defaultAction)
                    .disabled(show.overlayTitle.isEmpty && show.overlaySubtitle.isEmpty && !show.overlayVisible)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(18)
        .frame(width: 360)
    }
}

struct RecordingSavedRow: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary
    let url: URL
    let duration: TimeInterval

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            mainRow
            // Sends the whole take, once its parts are joined.
            PodGlueSendRow(file: url).disabled(camera.joining)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.green.opacity(0.08))
    }

    private var mainRow: some View {
        HStack(spacing: 10) {
            if camera.joining {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(camera.joining ? "Joining the new part onto the take…" : "Recording saved").bold()
                Text("\(url.lastPathComponent) · \(Self.length(duration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let note = camera.takeNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if camera.continuable?.files.program == url {
                Button { camera.continueLastTake() } label: {
                    Label("Continue This Take", systemImage: "arrow.right.to.line")
                }
                .disabled(camera.joining || camera.countdown != nil)
                .help("Record more onto the end of this take: the new part is joined on as one file, and the prompter picks up on the line it stopped on")
            }
            TranscriptStatus()
            Group {
                if scripts.lastTake != nil {
                    Button { scripts.markLastTakeBest() } label: {
                        Label("Best Take",
                              systemImage: scripts.lastTakeIsBest ? "star.fill" : "star")
                    }
                    .tint(scripts.lastTakeIsBest ? .yellow : nil)
                    .disabled(scripts.lastTakeIsBest)
                    .help("Mark this take as the script's best")
                    if let last = scripts.lastTake,
                       let take = scripts.takes(for: last.script).first(where: { $0.id == last.take }),
                       take.best || take.finished != nil || scripts.finishing[take.id] != nil {
                        // Star, then Clean Up, then Finish.
                        if scripts.canCleanUp(last.script) {
                            CleanupButton(take: take, scriptID: last.script, titled: true)
                        }
                        FinishControl(take: take, scriptID: last.script)
                    }
                }
                Button("Open") { camera.openLastRecording() }
            }
            // Best Take and Finish act on the whole take, once its parts are joined.
            .disabled(camera.joining)
            // Everything else about the take, out of the way.
            Menu {
                if case .done(let transcript) = camera.transcript {
                    Button("Open Transcript") { NSWorkspace.shared.open(transcript) }
                    Button("Copy Transcript Text") {
                        if let text = try? String(contentsOf: transcript, encoding: .utf8) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                    }
                    Divider()
                }
                if let last = scripts.lastTake,
                   let take = scripts.takes(for: last.script).first(where: { $0.id == last.take }) {
                    Button(take.duration < Trailer.minimumSpeech ? "Too short for a trailer" : "Make a Trailer…") {
                        scripts.openTrailer(take.id, in: last.script)
                    }
                        .disabled(camera.joining || take.duration < Trailer.minimumSpeech || !scripts.hasTranscript(take)
                                  || scripts.trailerMaking[take.id] == .working)
                    Divider()
                }
                Button("Show in Finder") { camera.revealLastRecording() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Transcript, trailer and Finder")
            Button { camera.savedRecording = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
    }

    private static func length(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Toolbar

/// The toolbar's screens chip: where the backdrop and the prompter are, at a glance. Its menu is
/// flat (no submenus: nested menus inside toolbar menus can ignore clicks) and holds only the
/// prompter's live switches and the way to Settings. Choosing screens is in Settings.
private struct ScreensMenu: View {
    @EnvironmentObject var show: ShowController
    @Environment(\.openSettings) private var openSettings

    private var status: String {
        let backdrop = show.backdropOff ? "Backdrop off"
            : show.backdropWaiting ? "Backdrop waiting for \(show.backdropScreenName ?? "")"
            : "Backdrop on \(show.outputScreen?.localizedName ?? "this screen")"
        let prompter = show.mirror.isMirrored ? "Prompter screen mirrors the main screen"
            : show.prompterScreen.map { "Prompter \(show.prompterOn ? "shown" : "hidden") (\($0.localizedName))" } ?? "No prompter screen"
        return "\(backdrop) · \(prompter)"
    }

    private var chip: String {
        ScreensChip.title(backdrop: show.backdropOff ? .off
                            : show.backdropWaiting ? .waiting
                            : .on(show.outputScreen?.localizedName ?? "This Screen"),
                          prompter: show.prompterScreenName == nil ? .none
                            : show.mirror.isMirrored ? .mirrored
                            : show.prompterOn ? .shown : .hidden)
    }

    var body: some View {
        Menu {
            // Plain items: a Picker or a submenu inside a toolbar menu can ignore clicks.
            ForEach(Array(ScreensChip.entries(canTogglePrompter: show.canTogglePrompter, prompterOn: show.prompterOn,
                                              offersClickThrough: show.seeThrough.offersClickThroughToggle,
                                              clickThrough: show.seeThrough.clickThrough).enumerated()), id: \.offset) { _, entry in
                switch entry {
                case .button(let action, let title):
                    Button(title) { perform(action) }
                case .toggle(let action, let title, let isOn):
                    Toggle(title, isOn: Binding(get: { isOn }, set: { _ in perform(action) }))
                case .divider:
                    Divider()
                }
            }
        } label: {
            Label(chip, systemImage: "display.2").labelStyle(.titleAndIcon)
        }
        .fixedSize()
        .help(status)
    }

    private func perform(_ action: ScreensChip.Action) {
        switch action {
        case .togglePrompter: show.prompterOn.toggle()
        case .clickThrough: show.seeThrough.clickThrough.toggle()
        case .screenSettings:
            show.route(.screens)
            openSettings()
        case .prompterSettings:
            show.route(.prompter)
            openSettings()
        }
    }
}

/// What the screens chip says and offers (pure, tested). Its menu has no submenus: there is no
/// entry kind for one.
enum ScreensChip {
    enum Backdrop: Equatable { case off, waiting, on(String) }
    enum Prompter: Equatable { case none, shown, hidden, mirrored }
    enum Action: Equatable { case togglePrompter, clickThrough, screenSettings, prompterSettings }
    enum Entry: Equatable {
        case button(Action, String)
        case toggle(Action, String, isOn: Bool)
        case divider
    }

    static let maxNameLength = 18

    static func title(backdrop: Backdrop, prompter: Prompter) -> String {
        let backdropText: String
        switch backdrop {
        case .off: backdropText = "Off"
        case .waiting: backdropText = "Waiting"
        case .on(let name): backdropText = name.count > maxNameLength ? name.prefix(maxNameLength - 1) + "…" : name
        }
        let prompterText: String
        switch prompter {
        case .none: prompterText = "None"
        case .shown: prompterText = "On"
        case .hidden: prompterText = "Off"
        case .mirrored: prompterText = "Mirrored"
        }
        return "Backdrop: \(backdropText) · Prompter: \(prompterText)"
    }

    static func entries(canTogglePrompter: Bool, prompterOn: Bool, offersClickThrough: Bool, clickThrough: Bool) -> [Entry] {
        var entries: [Entry] = []
        if canTogglePrompter {
            // ⌃⌘P does the same, from any app.
            entries.append(.button(.togglePrompter, prompterOn ? "Hide Prompter" : "Show Prompter"))
        }
        if offersClickThrough {
            entries.append(.toggle(.clickThrough, "Prompter Click-Through (\(SeeThroughLogic.shortcutLabel))", isOn: clickThrough))
        }
        if !entries.isEmpty { entries.append(.divider) }
        entries.append(.button(.screenSettings, "Screen Settings…"))
        entries.append(.button(.prompterSettings, "Prompter Settings…"))
        return entries
    }
}

/// Settings → Screens: the backdrop screen and how it looks. Screen = None is the one way to
/// turn the backdrop off (the green screen is in Settings → Camera).
struct ScreenSettings: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Backdrop") {
                SettingsRow("Screen") {
                    Picker("Backdrop screen", selection: $show.backdropScreenName) {
                        Text("None (backdrop off)").tag(Optional(ShowController.backdropOffName))
                        ForEach(show.screens, id: \.displayID) { screen in
                            Text(screen.localizedName).tag(Optional(screen.localizedName))
                        }
                        if show.backdropWaiting, let name = show.backdropScreenName {
                            Text("\(name) (not connected)").tag(Optional(name))
                        }
                    }
                    .labelsHidden()
                    .help("Remembered by name: the backdrop waits for this screen if it isn't connected yet.")
                }
                SettingsRow("Scaling") {
                    Picker("Scaling", selection: $show.fill) {
                        Text("Fit (whole image)").tag(false)
                        Text("Fill (crop to screen)").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                SettingsRow("Background blur") {
                    PercentSlider(value: $show.backgroundBlur, range: 0...1)
                        .help("Softens the background on the backdrop, like a wider aperture. Lower thirds stay sharp.")
                }
                SettingsRow("Background brightness") {
                    PercentSlider(value: $show.backgroundBrightness, range: BackdropDimming.range)
                        .help("Dims the background on the backdrop when the TV is brighter than you on camera. Lower thirds and overlays stay at full brightness.")
                }
                SettingsRow("Video speed") {
                    BackdropSpeedPicker(show: show)
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help("Slows down background videos so they're calmer behind you. Also next to the play button in Backdrop mode.")
                }
                Toggle("Hide the mouse pointer on the backdrop screen", isOn: $show.hideCursor)
                SettingsFooter("None turns the backdrop off and frees the screen (also Show → Turn Backdrop Off, ⇧⌘O). During a show, Blackout (B) blanks it and Clear (⌘⌫) takes the background off.")
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

/// Settings → Prompter: one set of settings for the prompter, wherever it shows.
struct PrompterSettings: View {
    @EnvironmentObject var show: ShowController
    @EnvironmentObject var scripts: ScriptLibrary
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Prompter") {
                SettingsRow("Screen") {
                    Picker("Prompter screen", selection: $show.prompterScreenName) {
                        Text("None").tag(String?.none)
                        // Every screen is offered; picking the backdrop's screen turns the backdrop off.
                        ForEach(show.screens, id: \.displayID) { screen in
                            Text(screen.localizedName + (screen.displayID == show.outputScreenID ? " (now the backdrop)" : ""))
                                .tag(Optional(screen.localizedName))
                        }
                    }
                    .labelsHidden()
                }
                DimmingControls(settings: show.seeThrough)
                SettingsFooter("Below 100%, a Zoom window on the prompter screen shows behind the script.")
            }

            Divider()

            SettingsSection("Text") {
                SettingsRow("Text size") {
                    PercentSlider(value: $scripts.textSize, range: 0.6...1.6)
                }
                SettingsRow("Text margins") {
                    PercentSlider(value: $scripts.textMargin, range: 0.05...0.35)
                        .help("Space on each side of the script. Wider margins keep the text near the lens, so your eyes move less.")
                }
            }

            Divider()

            SettingsSection("You and the glass") {
                Toggle("Small self-view", isOn: $show.prompterSelfView)
                Toggle("Mirror the self-view", isOn: $show.prompterMirror)
                Toggle("Flip for prompter glass", isOn: $show.prompterFlip)
                    .help("Flips the script for beam-splitter glass. On a see-through prompter, what's behind it appears mirrored in the glass.")
            }

            Divider()

            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Show the script when one is open", isOn: $show.prompterShowsScript)
                    MirrorSettingsRow(show: show, mirror: show.mirror)
                    Button("Open Prompter Window") { openWindow(id: "prompter") }
                        .help("For a setup without a separate prompter screen: put this window wherever you read from.")
                    SettingsFooter("A mirrored screen counts as one screen; to use the prompter as its own, turn mirroring off in System Settings → Displays.")
                }
                .padding(.top, 8)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

/// The prompter screen's dimming, and click-through and sharing once it's see-through.
private struct DimmingControls: View {
    @ObservedObject var settings: SeeThroughPrompter

    var body: some View {
        SettingsRow("Dimming") {
            PercentSlider(value: $settings.dimming, range: 0...1)
                .help("100% is the solid black prompter. Lower it to see a Zoom window on the prompter screen behind the script.")
        }
        if settings.seeThrough {
            Toggle("Click-through (\(SeeThroughLogic.shortcutLabel))", isOn: $settings.clickThrough)
                .help("Clicks go to the window behind the prompter. \(SeeThroughLogic.shortcutLabel) works from any app, and the StageView menu bar icon always has the switch.")
            Toggle("Hide from screen sharing", isOn: $settings.hideFromSharing)
                .help("Hides the see-through prompter from Zoom, Teams, other screen sharing and screen recordings. StageView's own recordings never include the prompter.")
        }
    }
}

/// A titled group in the Screens and Prompter tabs.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content
        }
    }
}

/// A label in a fixed column, so nothing is cut off, and its control beside it.
struct SettingsRow<Control: View>: View {
    static var labelWidth: CGFloat { 130 }
    let label: String
    @ViewBuilder let control: Control

    init(_ label: String, @ViewBuilder control: () -> Control) {
        self.label = label
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .frame(width: Self.labelWidth, alignment: .leading)
            control
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One line of explanation under a section.
struct SettingsFooter: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A slider with its value as a percentage beside it.
struct PercentSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        HStack(spacing: 8) {
            Slider(value: $value, in: range)
            Text("\(Int((value * 100).rounded()))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

// MARK: - Shared pieces

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color, in: Capsule())
    }
}

struct RemotePanel: View {
    @ObservedObject var remote: RemoteServer
    let agents: AgentServer

    var body: some View {
        VStack(spacing: 12) {
            Text("Phone Remote & Stream Deck").font(.headline)
            Toggle("Allow control from phones and Stream Deck", isOn: $remote.enabled)
                .toggleStyle(.switch)
            if let url = remote.url {
                if let qr = remote.qrCode(for: url.absoluteString) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                }
                Text("Scan with your phone's camera.\nYour phone must be on the same Wi-Fi as this Mac.")
                    .multilineTextAlignment(.center)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(url.absoluteString)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    }
                    Button("New Key…") { confirmNewKey() }
                        .help("Make a new link. Old phone links and Stream Deck keys stop working.")
                }

                Divider()
                StreamDeckLinks(token: remote.token)
            } else {
                Text(remote.status)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            AgentPanel(agents: agents)
        }
        .padding(20)
        .frame(width: 420)
    }

    private func confirmNewKey() {
        let alert = NSAlert()
        alert.messageText = "Make a new remote key?"
        alert.informativeText = "Phones using the current link, and Stream Deck keys set up with it, will stop working. Scan the new QR code and copy the Stream Deck links again."
        alert.addButton(withTitle: "Make New Key")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { remote.newKey() }
    }
}

/// The camera in the left monitor, with camera, microphone and mirror choices in the corner.
private struct CameraFeed: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var show: ShowController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        ProgramView(display: camera.display, operatorPreview: true)
            .background(Color.black)
            .overlay {
                if let count = camera.countdown {
                    Text("\(count)")
                        .font(.system(size: 96, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 10)
                }
            }
            .overlay {
                if let message = camera.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .overlay { FramingOverlay(guides: camera.framing, signal: camera.signal) }
            .overlay(alignment: .topLeading) { LookBeforeBadge(look: camera.pictureLook) }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 4) {
                    SignalIndicator(signal: camera.signal)
                    PictureQualityButton(look: camera.pictureLook)
                    CanonPreviewButton(canon: camera.canon, switcher: camera.atem, recording: camera.isRecording || camera.countdown != nil)
                    AtemPreviewButton(switcher: camera.atem)
                    Menu {
                        Section("Framing (preview and prompter only)") {
                            FramingMenuItems(guides: camera.framing)
                        }
                        Divider()
                        Button("Open in Separate Window") { openWindow(id: "camera") }
                        Button("Show Last Recording in Finder") { camera.revealLastRecording() }
                            .disabled(camera.lastRecording == nil)
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .padding(6)
                .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
            }
            .onAppear { camera.activate() }
            .onDisappear { camera.deactivate() }
    }
}

/// Transcript progress in the "Recording saved" bar (its actions are in the bar's … menu).
private struct TranscriptStatus: View {
    @EnvironmentObject var camera: CameraController

    var body: some View {
        switch camera.transcript {
        case .working:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Transcribing…").foregroundStyle(.secondary)
            }
        case .failed(let reason):
            Label("No transcript", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .help(reason)
        case .done, nil:
            EmptyView()
        }
    }
}

/// Links for Stream Deck's built-in Website action ("GET request in background"), grouped and
/// collapsed: most people set these up once, if ever.
private struct StreamDeckLinks: View {
    @EnvironmentObject var show: ShowController
    let token: String

    var body: some View {
        StreamDeckLinkList(token: token, overlays: show.webOverlays)
    }
}

private struct StreamDeckLinkList: View {
    let token: String
    @ObservedObject var overlays: WebOverlays

    var body: some View {
        let groups = StreamDeckCatalog.groups(overlayNames: overlays.overlays.map(\.name))
        DisclosureGroup("Stream Deck links (\(groups.reduce(0) { $0 + $1.links.count }))") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add a Website action, paste a link, and turn on \u{201C}GET request in background\u{201D}. For one background use action=live&name=Background Name.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(groups, id: \.title) { group in
                    Text(group.title).font(.subheadline.bold()).padding(.top, 6)
                    ForEach(group.links, id: \.action) { link in
                        HStack {
                            Text(link.title)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(StreamDeckCatalog.url(link.action, token: token), forType: .string)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
    }
}

/// The Stream Deck links offered in Settings → Remote. Titles follow the app's words; the
/// actions are the remote's own names and never change.
enum StreamDeckCatalog {
    struct Link {
        let title: String
        let action: String
    }
    struct Group {
        let title: String
        let links: [Link]
    }

    static let groups: [Group] = [
        Group(title: "Backdrop", links: [
            Link(title: "Go Live", action: "go"), Link(title: "Next background", action: "next"),
            Link(title: "Previous background", action: "prev"), Link(title: "Blackout", action: "blackout"),
            Link(title: "Clear", action: "clear"), Link(title: "Lower third on/off", action: "text"),
        ]),
        Group(title: "Slides", links: [
            Link(title: "Next slide", action: "slide-next"), Link(title: "Previous slide", action: "slide-prev"),
        ]),
        Group(title: "Prompter", links: [
            Link(title: "Rehearse / pause", action: "prompter"), Link(title: "Next script", action: "script-next"),
            Link(title: "Previous script", action: "script-prev"), Link(title: "Prompter show/hide", action: "prompter-screen"),
            Link(title: "Prompter click-through on/off", action: "prompter-clickthrough&state=toggle"),
            Link(title: "Prompter click-through off", action: "prompter-clickthrough&state=off"),
            Link(title: "Prompter dimming 0%", action: "prompter-opacity&value=0"),
            Link(title: "Prompter dimming 50%", action: "prompter-opacity&value=50"),
            Link(title: "Prompter dimming 100% (solid)", action: "prompter-opacity&value=100"),
            Link(title: "Mirror main screen to prompter on/off", action: "mirror&state=toggle"),
            Link(title: "Mirror main screen on", action: "mirror&state=on"),
            Link(title: "Mirror main screen off", action: "mirror&state=off"),
        ]),
        Group(title: "Recording", links: [
            Link(title: "Record / Stop", action: "record"), Link(title: "Pause / Resume recording", action: "record-pause"),
            Link(title: "Pause recording", action: "record-pause&state=on"),
            Link(title: "Resume recording", action: "record-pause&state=off"),
            Link(title: "Best take (last recording)", action: "best"),
        ]),
        Group(title: "Camera", links: [
            Link(title: "Framing grid on/off", action: "grid"), Link(title: "Center lines on/off", action: "center-lines"),
            Link(title: "Centering hint on/off", action: "centering"),
            Link(title: "Look: Natural", action: "look&name=natural"), Link(title: "Look: Broadcast", action: "look&name=broadcast"),
            Link(title: "Look: Warm Studio", action: "look&name=warm-studio"), Link(title: "Look: Vibrant", action: "look&name=vibrant"),
            Link(title: "Look: Off", action: "look-off"),
        ]),
        Group(title: "Web overlays", links: [
            Link(title: "Web overlays on/off", action: "overlays&state=toggle"),
            Link(title: "Web overlays on", action: "overlays&state=on"),
            Link(title: "Web overlays off", action: "overlays&state=off"),
        ]),
    ]

    /// The fixed groups plus on, off and on/off links for each web overlay by name (what VOCA or
    /// any tool that calls a URL on a trigger would call).
    static func groups(overlayNames: [String]) -> [Group] {
        guard !overlayNames.isEmpty else { return groups }
        let links = overlayNames.flatMap { name -> [Link] in
            let encoded = queryValue(name)
            return [Link(title: "\(name) on/off", action: "overlay&name=\(encoded)&state=toggle"),
                    Link(title: "\(name) on", action: "overlay&name=\(encoded)&state=on"),
                    Link(title: "\(name) off", action: "overlay&name=\(encoded)&state=off")]
        }
        return groups + [Group(title: "Each web overlay", links: links)]
    }

    /// `name` for a query string: letters, digits and -._~ as they are, everything else escaped.
    static func queryValue(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? name
    }

    static func url(_ action: String, token: String) -> String {
        "http://127.0.0.1:\(RemoteServer.port)/api/command?k=\(token)&action=\(action)"
    }
}

/// Holds the camera (and the microphone, which runs in the same capture session) on while it's
/// in the view tree, without drawing anything.
struct CameraKeepAlive: View {
    @EnvironmentObject var camera: CameraController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { camera.activate() }
            .onDisappear { camera.deactivate() }
    }
}
