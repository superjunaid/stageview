import SwiftUI

/// StageView → Settings (⌘,): everything set up once rather than used during a show, in one
/// place, in the order you set things up: Screens, Prompter, Camera, Overlays, Recording, then
/// the remote and PodGlue. Buttons elsewhere open it on the matching tab and section (`SettingsRoute`).
struct SettingsView: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        TabView(selection: $show.settingsTab) {
            SettingsPage(tab: .screens) { ScreenSettings() }
                .tabItem { Label("Screens", systemImage: "display.2") }
                .tag(ShowController.SettingsTab.screens)
            SettingsPage(tab: .prompter) { PrompterSettings() }
                .tabItem { Label("Prompter", systemImage: "text.alignleft") }
                .tag(ShowController.SettingsTab.prompter)
            SettingsPage(tab: .camera) { CameraSettings() }
                .tabItem { Label("Camera", systemImage: "video") }
                .tag(ShowController.SettingsTab.camera)
            SettingsPage(tab: .overlays) { WebOverlaySettings(overlays: show.webOverlays) }
                .tabItem { Label("Overlays", systemImage: "captions.bubble") }
                .tag(ShowController.SettingsTab.overlays)
            SettingsPage(tab: .recording) { RecordingSettings() }
                .tabItem { Label("Recording", systemImage: "record.circle") }
                .tag(ShowController.SettingsTab.recording)
            SettingsPage(tab: .remote) { RemotePanel(remote: show.remote, agents: show.agents) }
                .tabItem { Label("Remote", systemImage: "iphone") }
                .tag(ShowController.SettingsTab.remote)
            PodGlueSettings()
                .settingsPage()
                .tabItem { Label("PodGlue", systemImage: "link") }
                .tag(ShowController.SettingsTab.podglue)
        }
    }
}

/// A section of a Settings tab that a button elsewhere can open Settings at.
enum SettingsAnchor: String, CaseIterable {
    case devices, framing, pictureQuality, greenScreen, signal, finishing
}

/// Where a button outside Settings takes you: a tab, and a section on it.
struct SettingsRoute: Equatable {
    let tab: ShowController.SettingsTab
    var section: SettingsAnchor?

    static let screens = SettingsRoute(tab: .screens)
    static let prompter = SettingsRoute(tab: .prompter)
    static let remote = SettingsRoute(tab: .remote)
    static let overlays = SettingsRoute(tab: .overlays)
    /// The camera and microphone status line in the deck.
    static let devices = SettingsRoute(tab: .camera, section: .devices)
    /// The Picture Quality button on the camera preview.
    static let pictureQuality = SettingsRoute(tab: .camera, section: .pictureQuality)
    /// The signal dot's popover: frame rate, format and the full report (under Advanced).
    static let signal = SettingsRoute(tab: .camera, section: .signal)
    /// The script library's … menu.
    static let finishing = SettingsRoute(tab: .recording, section: .finishing)

    /// The tab each section lives on.
    static func tab(for section: SettingsAnchor) -> ShowController.SettingsTab {
        switch section {
        case .devices, .framing, .pictureQuality, .greenScreen, .signal: return .camera
        case .finishing: return .recording
        }
    }
}

/// One scrolling tab, which scrolls to the routed section when it's for this tab.
private struct SettingsPage<Content: View>: View {
    @EnvironmentObject var show: ShowController
    let tab: ShowController.SettingsTab
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content }
                .onAppear { scroll(proxy) }
                .onChange(of: show.settingsSection) { scroll(proxy) }
                .onChange(of: show.settingsTab) { scroll(proxy) }
        }
        .settingsPage()
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard show.settingsTab == tab, let section = show.settingsSection,
              SettingsRoute.tab(for: section) == tab else { return }
        // After the tab has laid out (and Advanced has opened, for the signal).
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(section, anchor: .top) }
            show.settingsSection = nil
        }
    }
}

private extension View {
    /// Every tab the same size, so the window doesn't resize (and nudge the tab icons) when
    /// switching tabs. Taller pages scroll.
    func settingsPage() -> some View {
        frame(width: 500, height: 660, alignment: .top)
    }
}

/// Settings → Camera: which camera and microphone, the framing guides, Picture Quality and the
/// green screen; the camera's format and the signal report under Advanced.
struct CameraSettings: View {
    @EnvironmentObject var camera: CameraController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Camera and microphone") {
                SettingsRow("Camera") {
                    if camera.devices.isEmpty {
                        Text("None found. Connect a camera.").foregroundStyle(.secondary)
                    } else {
                        Picker("Camera", selection: Binding(get: { camera.selectedID ?? "" }, set: { camera.selectedID = $0 })) {
                            ForEach(camera.devices, id: \.uniqueID) { Text(CameraController.label(for: $0)).tag($0.uniqueID) }
                        }
                        .labelsHidden()
                    }
                }
                SettingsRow("Microphone") {
                    if camera.microphones.isEmpty {
                        Text("None found. Connect a microphone.").foregroundStyle(.secondary)
                    } else {
                        Picker("Microphone", selection: Binding(get: { camera.microphoneID ?? "" }, set: { camera.microphoneID = $0 })) {
                            ForEach(camera.microphones, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                        }
                        .labelsHidden()
                    }
                }
                if camera.isRecording {
                    SettingsFooter("The camera and microphone can't change during a recording.")
                }
            }
            .disabled(camera.isRecording)
            .id(SettingsAnchor.devices)

            Divider()

            SettingsSection("Framing guides") {
                FramingSettings(guides: camera.framing)
                SettingsFooter("On your preview and the prompter only, never in the recording.")
            }
            .id(SettingsAnchor.framing)

            Divider()

            CanonSettingsSection(canon: camera.canon, switcher: camera.atem, recording: camera.isRecording || camera.countdown != nil)

            Divider()

            AtemSettingsSection(switcher: camera.atem)

            Divider()

            PictureQualitySettingsSection(look: camera.pictureLook, signal: camera.signal)
                .id(SettingsAnchor.pictureQuality)

            Divider()

            SettingsSection("Green screen") {
                Toggle("Replace the background (green screen)", isOn: $camera.replaceBackground)
                SettingsRow("Strength") {
                    HStack {
                        Text("Less").font(.caption).foregroundStyle(.secondary)
                        Slider(value: $camera.keyStrength, in: 0.2...0.6)
                        Text("More").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!camera.replaceBackground)
                .help("More removes more of an unevenly lit screen; less keeps more of hair edges and dark objects.")
                SettingsFooter("Puts the live background behind you on camera, filling the whole picture.")
            }
            .id(SettingsAnchor.greenScreen)

            Divider()

            SignalSettingsSection(signal: camera.signal)
                .id(SettingsAnchor.signal)
        }
        .padding(22)
        .frame(width: 440)
    }
}

/// Grid, center lines and the centering hint (the camera preview's gear menu has them too).
private struct FramingSettings: View {
    @ObservedObject var guides: FramingGuides

    var body: some View {
        Toggle("Grid (thirds)", isOn: $guides.showGrid)
        Toggle("Center lines", isOn: $guides.showCenter)
        Toggle("Centering hint (face)", isOn: $guides.centeringHint)
            .help("Shows which way to move to be centered, from your face's position.")
    }
}

/// Settings → Recording: what a take makes and how best takes are finished; the extra files
/// are under Advanced.
struct RecordingSettings: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Recording") {
                Toggle("3-second countdown before recording", isOn: $camera.useCountdown)
                Toggle("Transcribe after recording (on this Mac)", isOn: $camera.transcribe)
            }
            .disabled(camera.isRecording)

            Divider()

            SettingsSection("Finishing") {
                Toggle("Finish a take as soon as I star it", isOn: $scripts.autoFinish)
                    .help("Off: starring marks the best take and makes its cover; press Clean Up to check the cuts, then Finish (the wand). On: starring cleans up the take with every cut Clean Up is sure of and finishes it straight away; the take then says \u{201C}Finished with N cuts, review\u{201D} so you can look them over and undo any.")
                SettingsRow("Loudness") {
                    Picker("Loudness", selection: $scripts.loudnessTarget) {
                        ForEach(scripts.finishingPreset.loudnessOptions(chosen: scripts.loudnessChoice)) {
                            Text($0.label).tag($0.id)
                        }
                    }
                    .labelsHidden()
                    .help("Signed in to PodGlue, this follows PodGlue's finishing preset until you pick one yourself.")
                }
                SettingsRow("Vertical version") {
                    Picker("Vertical version", selection: $scripts.vertical) {
                        Text("Off").tag(Finishing.Vertical.off)
                        Text("Picture only").tag(Finishing.Vertical.plain)
                        Text("With captions").tag(Finishing.Vertical.captions)
                    }
                    .labelsHidden()
                }
                SettingsFooter("Clean Up finds lines you read again, false starts, asides that aren't in the script and long pauses, so you can check the cuts first. Finishing trims the silence at both ends, levels your voice and writes captions. The original take is kept.")
            }
            .id(SettingsAnchor.finishing)

            Divider()

            SettingsSection("Files") {
                SettingsRow("Recordings") {
                    Button("Movies → StageView") {
                        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("StageView", isDirectory: true)
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
                SettingsRow("Finished videos") {
                    Button("Movies → StageView → Finished") {
                        try? FileManager.default.createDirectory(at: ScriptLibrary.finishedFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(ScriptLibrary.finishedFolder)
                    }
                }
            }

            Divider()

            // Says how many are on, so a file you asked for isn't hidden away.
            DisclosureGroup(RecordingSettings.advancedTitle(on: [camera.saveCleanCopy, camera.saveAudioFile, camera.recordISO])) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Also save a clean copy without graphics", isOn: $camera.saveCleanCopy)
                    Toggle("Save the audio as a separate file", isOn: $camera.saveAudioFile)
                    Toggle("Record ISO tracks", isOn: $camera.recordISO)
                    SettingsFooter("ISO tracks: the camera alone and every microphone channel as a WAV file, lined up for your editor.")
                }
                .disabled(camera.isRecording)
                .padding(.top, 8)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    static func advancedTitle(on switches: [Bool]) -> String {
        let count = switches.filter { $0 }.count
        return count == 0 ? "Advanced: extra files" : "Advanced: extra files (\(count) on)"
    }
}
