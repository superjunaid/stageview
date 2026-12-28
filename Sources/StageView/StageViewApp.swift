import AppKit
import SwiftUI

@main
struct StageViewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("StageView", id: "control") {
            ControlView()
                .environmentObject(appDelegate.show)
                .environmentObject(appDelegate.camera)
                .environmentObject(appDelegate.scripts)
                .environmentObject(appDelegate.podglue)
                .frame(minWidth: 1100, minHeight: 720)
                // Closing the window leaves StageView in the menu bar, with the backdrop still up
                // (AppDelegate watches for the close; minimizing keeps the Dock icon).
                .onAppear { NSApp.setActivationPolicy(.regular) }
        }
        .defaultSize(width: 1400, height: 880)

        Settings {
            SettingsView()
                .environmentObject(appDelegate.show)
                .environmentObject(appDelegate.camera)
                .environmentObject(appDelegate.scripts)
                .environmentObject(appDelegate.podglue)
        }

        MenuBarExtra("StageView", systemImage: "tv") {
            MenuBarMenu(show: appDelegate.show, camera: appDelegate.camera)
        }

        Window("StageView Slides", id: "slides") {
            SlidesWindowView().environmentObject(appDelegate.show)
        }
        .defaultSize(width: 960, height: 540)

        Window("Prompter", id: "prompter") {
            PrompterView()
                .environmentObject(appDelegate.show)
                .environmentObject(appDelegate.camera)
                .environmentObject(appDelegate.scripts)
        }
        .defaultSize(width: 1000, height: 600)

        Window("Camera", id: "camera") {
            CameraView().environmentObject(appDelegate.camera)
        }
        .defaultSize(width: 800, height: 500)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About StageView") { AppDelegate.showAbout() }
            }
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Show") { ShowCommands(show: appDelegate.show, camera: appDelegate.camera, scripts: appDelegate.scripts) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let show = ShowController()
    let camera = CameraController()
    let scripts = ScriptLibrary()
    let podglue = PodGlueStudio()

    func applicationDidFinishLaunching(_ notification: Notification) {
        show.camera = camera
        show.scripts = scripts
        show.podglue = podglue
        scripts.camera = camera
        camera.recordingName = { [unowned self] in scripts.recordingName }
        camera.onRecordingStarted = { [unowned self] continuing in
            scripts.recordingStarted(continuing: continuing)
            podglue.recordingStarted()
        }
        camera.onRecordingFinished = { [unowned self] in
            scripts.recordingFinished(file: $0, duration: $1)
            podglue.recordingFinished(file: $0, duration: $1)
        }
        camera.onRecordingPaused = { [unowned self] in scripts.recordingPaused($0) }
        camera.onContinueStopped = { [unowned self] in scripts.continueStopped() }
        camera.onTakeContinued = { [unowned self] in
            scripts.takeContinued(file: $0, duration: $1)
            podglue.takeContinued(file: $0, duration: $1)
        }
        camera.continueBlocker = { [unowned self] file in
            podglue.isSending(file) ? "This take is being sent to PodGlue. Continue it once the send has finished." : nil
        }
        podglue.recordingInProgress = { [unowned self] in camera.isRecording || camera.countdown != nil }
        scripts.finishBlocker = { [unowned self] file in
            podglue.isSending(file) ? "the last finished version is still being sent to PodGlue" : nil
        }
        podglue.scripts = scripts
        podglue.lowerThird = (
            get: { [unowned self] in LowerThirdPrefill.Text(title: show.overlayTitle, subtitle: show.overlaySubtitle) },
            set: { [unowned self] in
                show.overlayTitle = $0.title
                show.overlaySubtitle = $0.subtitle
            }
        )
        podglue.start()
        show.webOverlays.attach(layers: camera.compositor.webOverlays, signal: camera.signal)
        show.start()
        camera.atem.start()  // first, so a Canon waits until the ATEM has said if it's on air
        camera.canon.start(camera: camera)
        // Only closing the control window (not minimizing it) leaves StageView in the menu bar
        // without a Dock icon; a minimized window needs the Dock to come back from.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard (note.object as? NSWindow)?.title == "StageView" else { return }
            NSApp.setActivationPolicy(.accessory)
        }
        // `open StageView.app --args -openSettings camera` opens Settings on that tab (the old
        // `finishing` opens Recording, where finishing lives now), and
        // `-openSettings about` the About panel (for screenshots).
        let requested = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["openSettings"] as? String
        if requested == "about" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Self.showAbout() }
        }
        if let tab = requested, let settingsTab = ShowController.SettingsTab(argument: tab) {
            show.settingsTab = settingsTab
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                // The app menu's own Settings… item, as if ⌘, were pressed.
                if let menu = NSApp.mainMenu?.items.first?.submenu,
                   let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                    menu.performActionForItem(at: index)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon brings the control window back, from the Dock if it was minimized.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        !Self.showControlWindow()
    }

    /// About StageView: the standard panel (icon, name, version, copyright) with a short
    /// description and links underneath.
    static func showAbout() {
        let font = NSFont.systemFont(ofSize: 11)
        func paragraph(spacingBefore: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.paragraphSpacingBefore = spacingBefore
            return style
        }
        func line(_ text: String, color: NSColor = .secondaryLabelColor, link: String? = nil, gap: CGFloat = 0) -> NSAttributedString {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph(spacingBefore: gap)]
            if let link, let url = URL(string: link) { attributes[.link] = url }
            return NSAttributedString(string: text, attributes: attributes)
        }
        // A short description, then one link per line, then who made it.
        let text = NSMutableAttributedString()
        text.append(line("The studio app for Mac: the backdrop behind you, a prompter that follows your voice, slides with your notes, and recordings that come out ready to post.\n"))
        text.append(line("homestudiomastery.com/stageview\n", link: "https://homestudiomastery.com/stageview", gap: 10))
        text.append(line("What's new\n", link: "https://homestudiomastery.com/stageview#whats-new", gap: 4))
        text.append(line("Made by Home Studio Mastery", color: .tertiaryLabelColor, gap: 10))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: text])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Brings back the control window if it exists (minimized or behind other windows).
    /// Returns false when it was closed, so the caller opens a new one.
    @discardableResult
    static func showControlWindow() -> Bool {
        guard let window = NSApp.windows.first(where: { $0.title == "StageView" && ($0.isVisible || $0.isMiniaturized) })
        else { return false }
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// Lets an in-progress recording finish writing, and a Canon be let go, before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let canon = camera.canon
        guard camera.isRecording || !canon.cameras.isEmpty else { return .terminateNow }
        if camera.atem.state.onAir, !canon.cameras.isEmpty, !Self.confirmQuitOnAir() { return .terminateCancel }
        canon.stopConnecting()
        let leave = { canon.letGo { sender.reply(toApplicationShouldTerminate: true) } }
        if camera.isRecording { camera.stopRecording { leave() } } else { leave() }
        return .terminateLater
    }

    /// Letting go of a Canon can blink its picture, which the ATEM would record or stream.
    private static func confirmQuitOnAir() -> Bool {
        let alert = NSAlert()
        alert.messageText = "The ATEM is recording or streaming"
        alert.informativeText = "Quitting StageView lets go of the Canon, and its picture may blink."
        alert.addButton(withTitle: "Keep StageView Open")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Files dropped on the Dock icon, or opened with `open -a StageView <files>`.
    func application(_ application: NSApplication, open urls: [URL]) {
        // stageview:// links are PodGlue's sign-in coming back; the sign-in window handles those.
        show.add(urls.filter { $0.scheme != PodGlueConfig.callbackScheme })
    }
}

/// The Show menu: actions only, grouped by what they act on. Single-key shortcuts (Return,
/// arrows, Space, B, R, T, P) are handled in ShowController.handleKey so they don't fire while
/// typing; the hints in brackets are just for discoverability.
struct ShowCommands: View {
    @ObservedObject var show: ShowController
    @ObservedObject var camera: CameraController
    @ObservedObject var scripts: ScriptLibrary
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Section("Recording") {
            Button(camera.isRecording ? "Stop Recording" : "Start Recording") { camera.toggleRecording() }
                .keyboardShortcut("r", modifiers: [.command])
            Button(camera.isPaused ? "Resume Recording" : "Pause Recording") { camera.togglePause() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!camera.isRecording)
            Button("Continue Last Take") { camera.continueLastTake() }
                .disabled(camera.isRecording || camera.countdown != nil || camera.joining || camera.continuable == nil)
            Button(scripts.running ? "Pause Prompter  (P)" : "Rehearse  (P)") { scripts.toggle() }
                .disabled(scripts.script == nil)
        }
        Section("Prompter") {
            PrompterMenuItems(show: show, settings: show.seeThrough, withShortcuts: true)
            MirrorCommand(show: show, mirror: show.mirror)
        }
        Section("Slides") {
            Button(show.arrowsMoveSlides ? "Next Slide  (→)" : "Next Slide") { show.stepSlide(1) }
                .disabled(show.presentation == nil)
            Button(show.arrowsMoveSlides ? "Previous Slide  (←)" : "Previous Slide") { show.stepSlide(-1) }
                .disabled(show.presentation == nil)
        }
        Section("Backdrop") {
            Button("Go Live with Selection  (Return)") { show.goLiveSelected() }
                .disabled(show.selection == nil)
            Button(show.arrowsMoveSlides ? "Next Background" : "Next Background  (→)") { show.step(1) }
            Button(show.arrowsMoveSlides ? "Previous Background" : "Previous Background  (←)") { show.step(-1) }
            Button(show.isPlaying ? "Pause Video  (Space)" : "Play Video  (Space)") { show.togglePlay() }
            Button("Restart Video  (R)") { show.restart() }
            Toggle("Blackout  (B)", isOn: $show.blackout)
            Button("Clear Backdrop") { show.perform(.clear) }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(show.live == nil)
            // The one off switch: the same as Screen = None in Settings → Screens.
            Button(BackdropControl.powerTitle(off: show.backdropOff)) { show.perform(.power(.toggle)) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(show.backdropOff && !show.canTurnBackdropOn)
        }
        Section("Lower Third") {
            Button(show.overlayVisible ? "Hide Lower Third  (T)" : "Show Lower Third  (T)") { show.overlayVisible.toggle() }
        }
        Section("Web Overlays") {
            WebOverlayMenuItems(overlays: show.webOverlays) {
                show.route(.overlays)
                openSettings()
            }
        }
        Section("Mode") {
            ForEach(Array(ShowController.Mode.allCases.enumerated()), id: \.element) { index, mode in
                Toggle(mode.title, isOn: Binding(get: { show.mode == mode }, set: { if $0 { show.mode = mode } }))
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command])
            }
        }
        Section("Windows") {
            Button("Camera Preview…") { openWindow(id: "camera") }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Slides Window") { openWindow(id: "slides") }
                .disabled(show.presentation == nil)
            Button("Prompter Window…") { openWindow(id: "prompter") }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Phone Remote & Stream Deck…") {
                show.route(.remote)
                openSettings()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        }
    }
}

/// The menu bar menu, for while Zoom or anything else is in front: what's on the backdrop, the
/// few live switches, and a way back to the control window. Prompter Click-Through is always
/// here while it's on: it's the way back when clicks pass through the prompter.
struct MenuBarMenu: View {
    @ObservedObject var show: ShowController
    @ObservedObject var camera: CameraController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(show.blackout ? "Backdrop: blacked out" : "Backdrop: \(show.live.map(show.displayName) ?? "nothing live")")
        Divider()
        Button(camera.isRecording ? "Stop Recording" : "Start Recording") { camera.toggleRecording() }
        if camera.isRecording {
            Button(camera.isPaused ? "Resume Recording" : "Pause Recording") { camera.togglePause() }
        }
        PrompterMenuItems(show: show, settings: show.seeThrough)
        Toggle("Blackout", isOn: $show.blackout)
        Menu("Backgrounds") {
            ForEach(show.items) { item in
                Toggle(show.displayName(item), isOn: Binding(get: { show.live?.id == item.id }, set: { _ in
                    show.selection = item.id
                    show.goLive(item)
                }))
            }
        }
        .disabled(show.items.isEmpty)
        if let deck = show.presentation {
            Divider()
            Text("\(deck.title): slide \(show.slide + 1) of \(deck.count)")
            Button("Next Slide") { show.stepSlide(1) }
            Button("Previous Slide") { show.stepSlide(-1) }
        }
        Divider()
        Button("Open StageView") {
            if !AppDelegate.showControlWindow() { openWindow(id: "control") }
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit StageView") { NSApp.terminate(nil) }
    }
}
