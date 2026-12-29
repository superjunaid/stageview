import AppKit
import AVFoundation
import Combine
import CoreImage
import SwiftUI
import QuickLookThumbnailing
import UniformTypeIdentifiers

struct MediaItem: Identifiable, Hashable {
    enum Kind: String { case image, video }

    let id = UUID()
    let url: URL
    let kind: Kind

    var name: String { url.deletingPathExtension().lastPathComponent }

    init?(url: URL) {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
        if type.conforms(to: .image) {
            kind = .image
        } else if type.conforms(to: .audiovisualContent) {
            kind = .video
        } else {
            return nil
        }
        self.url = url
    }
}

/// Where text overlays appear: on the camera picture (recorded), or on the backdrop screen.
enum OverlayTarget: String, CaseIterable {
    case camera, backdrop
}

enum OverlayStyle: String, CaseIterable {
    case lowerThird, centered
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

/// Single source of truth for what is on the output screen. The control window, the
/// output window and the phone remote all read and drive this. The output window and
/// the live preview share one AVPlayer, so the preview is the real thing.
final class ShowController: ObservableObject {
    @Published var items: [MediaItem] = [] { didSet { save() } }
    @Published var selection: MediaItem.ID? { didSet { loadPreview() } }
    @Published private(set) var live: MediaItem?
    @Published private(set) var liveImage: NSImage?
    @Published private(set) var previewImage: NSImage?
    @Published private(set) var thumbnails: [MediaItem.ID: NSImage] = [:]

    @Published var blackout = false { didSet { updateCameraBackground() } }
    @Published var fill = false
    /// Softens the background on the TV, 0–1 (see MediaCanvas).
    @Published var backgroundBlur = UserDefaults.standard.double(forKey: "backgroundBlur") {
        didSet {
            UserDefaults.standard.set(backgroundBlur, forKey: "backgroundBlur")
            videoBlur.amount = backgroundBlur
        }
    }
    /// Dims the background on the TV, 0.2–1 (1 = as is). For when the TV is brighter than the
    /// presenter on camera. Applied to images, videos and the green-screen background alike.
    @Published var backgroundBrightness: Double = {
        let stored = UserDefaults.standard.object(forKey: "backgroundBrightness") as? Double ?? 1
        return BackdropDimming.clamp(stored)
    }() {
        didSet {
            let clamped = BackdropDimming.clamp(backgroundBrightness)
            if clamped != backgroundBrightness { backgroundBrightness = clamped; return }
            UserDefaults.standard.set(backgroundBrightness, forKey: "backgroundBrightness")
            videoBlur.brightness = backgroundBrightness
            updateCameraBackground()
        }
    }
    /// Shared with the video compositor, which runs off the main thread.
    private let videoBlur = VideoBlur()
    @Published var loopVideo = true
    /// Backdrop videos start silent every time StageView opens, so their sound can't get into a
    /// recording by surprise. Turned on by hand, it stays on until StageView quits.
    @Published var muted = true { didSet { player.isMuted = muted } }
    /// How fast backdrop videos play; remembered.
    @Published var videoSpeed = BackdropSpeed.stored(UserDefaults.standard) {
        didSet {
            UserDefaults.standard.set(videoSpeed, forKey: BackdropSpeed.key)
            applyVideoSpeed()
        }
    }

    @Published var overlayTitle = "" { didSet { scheduleGraphicsUpdate() } }
    @Published var overlaySubtitle = "" { didSet { scheduleGraphicsUpdate() } }
    @Published var overlayStyle = OverlayStyle.lowerThird { didSet { scheduleGraphicsUpdate() } }
    @Published var overlayVisible = false { didSet { scheduleGraphicsUpdate() } }
    @Published var overlayTarget = OverlayTarget(rawValue: UserDefaults.standard.string(forKey: "overlayTarget") ?? "") ?? .camera {
        didSet {
            UserDefaults.standard.set(overlayTarget.rawValue, forKey: "overlayTarget")
            scheduleGraphicsUpdate()
        }
    }

    /// The prompter screen shows a big self-view and the recording timer. Remembered by name,
    /// since display IDs can change between restarts.
    @Published var prompterScreenName = UserDefaults.standard.string(forKey: "prompterScreen") {
        didSet {
            UserDefaults.standard.set(prompterScreenName, forKey: "prompterScreen")
            // Choosing the backdrop's screen for the prompter turns the backdrop off.
            if let name = prompterScreenName, backdropScreenName == name { backdropScreenName = Self.backdropOffName }
            updateOutput()
        }
    }
    /// The prompter screen can be switched off to use that screen for other things; the chosen
    /// screen is kept for when it's switched back on.
    @Published var prompterOn = UserDefaults.standard.object(forKey: "prompterOn") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(prompterOn, forKey: "prompterOn")
            updateOutput()
        }
    }
    /// Mirror the self-view, like looking in a mirror.
    @Published var prompterMirror = UserDefaults.standard.object(forKey: "prompterMirror") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prompterMirror, forKey: "prompterMirror") }
    }
    /// Flip everything for prompter glass, which reflects the screen backwards.
    @Published var prompterFlip = UserDefaults.standard.bool(forKey: "prompterFlip") {
        didSet { UserDefaults.standard.set(prompterFlip, forKey: "prompterFlip") }
    }

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    var scrubbing = false

    @Published private(set) var screens: [NSScreen] = []
    /// The backdrop screen, remembered by name ("SAMSUNG"). Display IDs can change between
    /// restarts and a TV can wake up after StageView opens, so the name is what's kept: the
    /// backdrop waits for that screen rather than landing on another one.
    /// An empty name means the backdrop is off, which is how StageView starts: nothing goes on
    /// any screen until one is picked in the Screens panel.
    @Published var backdropScreenName: String? = UserDefaults.standard.string(forKey: "backdropScreen") ?? "" {
        didSet {
            UserDefaults.standard.set(backdropScreenName, forKey: "backdropScreen")
            // One screen can't be both: the backdrop takes it from the prompter.
            if let name = backdropScreenName, !name.isEmpty, prompterScreenName == name { prompterScreenName = nil }
            // Remembered so Turn Backdrop On (⇧⌘O) can put it back on the same screen.
            if let name = backdropScreenName, !name.isEmpty {
                UserDefaults.standard.set(name, forKey: BackdropControl.lastScreenKey)
            }
            updateOutput()
        }
    }
    static let backdropOffName = ""
    var backdropOff: Bool { backdropScreenName == Self.backdropOffName }
    /// Where the control window lives ("Odyssey G50F"), so it can be put back there.
    private var controlScreenName = UserDefaults.standard.string(forKey: "controlScreen") {
        didSet { UserDefaults.standard.set(controlScreenName, forKey: "controlScreen") }
    }
    @Published var hideCursor = true
    @Published var importing = false
    /// Set at launch so the phone remote can start and stop recording.
    weak var camera: CameraController?
    /// Mirroring the main screen onto the prompter screen (for Zoom in the glass), and back.
    let mirror = DisplayMirror()
    /// The prompter screen's dimming (see-through below 100%), click-through and sharing.
    let seeThrough = SeeThroughPrompter()
    /// Browser-source pages (VOCA captions and graphics) over the camera and the backdrop.
    let webOverlays = WebOverlays()
    weak var scripts: ScriptLibrary?
    /// For AI agents' PodGlue tools.
    weak var podglue: PodGlueStudio?
    /// The left monitor shows the camera, or the next item to go live.
    /// What the left monitor shows: the program (camera + graphics), the next background, or the script.
    enum MonitorMode: String { case program, next, script, slides }
    @Published var monitorMode = MonitorMode(rawValue: UserDefaults.standard.string(forKey: "monitorMode") ?? "") ?? .program {
        didSet { UserDefaults.standard.set(monitorMode.rawValue, forKey: "monitorMode") }
    }
    /// What the control window is set up for. Each mode shows only its own library, monitor
    /// choices and controls: recording from scripts, presenting slides, or running the backdrop.
    enum Mode: String, CaseIterable {
        case record, present, backdrop

        var title: String {
            switch self {
            case .record: "Record"
            case .present: "Present"
            case .backdrop: "Backdrop"
            }
        }

        var symbol: String {
            switch self {
            case .record: "record.circle"
            case .present: "rectangle.on.rectangle"
            case .backdrop: "photo.on.rectangle"
            }
        }

        /// The two views the left monitor offers in this mode; the first is the default.
        /// Record and Present record from the camera, so it stays on in those modes even while the
        /// Script or Slides tab is showing instead of the camera preview.
        var keepsCameraOn: Bool { self != .backdrop }

        var monitorModes: [MonitorMode] {
            switch self {
            case .record: [.script, .program]
            case .present: [.slides, .program]
            case .backdrop: [.next, .program]
            }
        }
    }
    @Published var mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "")
        ?? ShowController.modeFromOldTab(UserDefaults.standard.string(forKey: "libraryTab")) {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            if !mode.monitorModes.contains(monitorMode) { monitorMode = mode.monitorModes[0] }
        }
    }
    /// Versions before modes had library tabs; start in the matching mode.
    private static func modeFromOldTab(_ tab: String?) -> Mode {
        switch tab {
        case "scripts": .record
        case "slides": .present
        default: .backdrop
        }
    }
    @Published var showingLowerThird = false
    /// The camera signal popover (the dot on the camera preview).
    @Published var showingSignal = false
    /// Which tab the Settings window opens on.
    enum SettingsTab: String, CaseIterable {
        case screens, prompter, camera, overlays, recording, remote, podglue

        /// A tab by name, as `-openSettings <name>` gives it. Finishing (a tab until 0.17)
        /// is part of Recording now.
        init?(argument: String) {
            switch argument.lowercased() {
            case "finishing": self = .recording
            case "picture", "signal": self = .camera
            case "overlay", "web-overlays": self = .overlays
            default: self.init(rawValue: argument.lowercased())
            }
        }
    }
    @Published var settingsTab = SettingsTab.screens
    /// The section the open Settings tab scrolls to (set by `route`, cleared once shown).
    @Published var settingsSection: SettingsAnchor?
    /// Settings → Camera → Advanced (frame rate, format, signal report), opened by Signal links.
    @Published var cameraAdvancedExpanded = false

    /// Points Settings at a tab and a section on it; the caller then opens Settings.
    func route(_ route: SettingsRoute) {
        settingsTab = route.tab
        settingsSection = route.section
        if route.section == .signal { cameraAdvancedExpanded = true }
    }
    /// With a script open, the prompter shows it (with a small self-view) instead of the full self-view.
    @Published var prompterShowsScript = UserDefaults.standard.object(forKey: "prompterShowsScript") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prompterShowsScript, forKey: "prompterShowsScript") }
    }
    @Published var prompterSelfView = UserDefaults.standard.object(forKey: "prompterSelfView") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prompterSelfView, forKey: "prompterSelfView") }
    }

    /// The open slide deck. While one is open, the prompter shows the slide, notes and next slide,
    /// and the arrow keys (and clickers) move through the slides instead of the backgrounds.
    @Published private(set) var presentation: Presentation?
    @Published private(set) var slide = 0
    @Published var importingDeck = false
    @Published var deckError: String?
    /// The error is that Keynote isn't installed, so the alert can offer to get it.
    @Published var deckErrorNeedsKeynote = false
    /// A Keynote export in progress: the file's name.
    @Published private(set) var deckLoading: String?
    /// Decks opened before, newest first, for the Slides tab.
    @Published private(set) var recentDecks: [URL] = (UserDefaults.standard.stringArray(forKey: "recentDecks") ?? [])
        .map(URL.init(fileURLWithPath:)).filter { FileManager.default.fileExists(atPath: $0.path) }

    let player = AVPlayer()
    let previewPlayer = AVPlayer()
    private(set) lazy var remote = RemoteServer(show: self)
    /// AI agents on this Mac (the stageview-mcp helper), separate from the phone remote.
    private(set) lazy var agents: AgentServer = {
        // Made on the main thread, like everything else here (start() and the Settings window).
        let runner = MainActor.assumeIsolated { AgentToolRunner(studio: LiveStudio(show: self)) }
        return AgentServer { await runner.run($0) }
    }()
    private lazy var output = ScreenWindowController(title: "StageView Backdrop") { [unowned self] in
        AnyView(OutputView(onScreen: true).environmentObject(self))
    }
    private lazy var prompter = ScreenWindowController(title: "StageView Prompter") { [unowned self] in
        AnyView(PrompterView(onPrompterScreen: true).environmentObject(self).environmentObject(camera!).environmentObject(scripts!))
    }
    /// ⌃⌘T from any app, while a see-through prompter screen is up.
    private lazy var clickThroughHotKey = GlobalHotKey.clickThrough { [weak self] in self?.seeThrough.clickThrough.toggle() }
    /// ⌃⌘P from any app, whenever a prompter screen is picked.
    private lazy var prompterHotKey = GlobalHotKey.prompterToggle { [weak self] in
        guard let self, self.canTogglePrompter else { return }
        self.prompterOn.toggle()
    }
    private var graphicsUpdateScheduled = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private var timeObserver: Any?
    private var keyMonitor: Any?
    private var cursorTimer: Timer?
    private var cursorHidden = false
    private var lastMouseLocation = CGPoint.zero
    private var lastMouseMove = Date.now
    private var awakeActivity: NSObjectProtocol?
    private let storeKey = "playlistBookmarks"

    var selectedItem: MediaItem? { selection.flatMap(item(id:)) }

    // MARK: Names

    /// Names given to backgrounds in StageView, by file path. The files themselves aren't renamed.
    @Published private var customNames: [String: String] = UserDefaults.standard.dictionary(forKey: "backgroundNames") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(customNames, forKey: "backgroundNames") }
    }

    /// What a background is called on screen: the name given to it, or a readable version of the
    /// file name ("Background 3" for camera-roll style names like 0E5BEFC2-8B20-…).
    func displayName(_ item: MediaItem) -> String {
        if let custom = customNames[item.url.resolvingSymlinksInPath().path] { return custom }
        // "TheMatrixVertical-8Minute" → "The Matrix Vertical 8 Minute"
        let readable = item.name
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let letters = readable.filter(\.isLetter)
        let looksLikeCode = readable.count >= 16 && letters.allSatisfy { "abcdefABCDEF".contains($0) }
            && readable.filter(\.isNumber).count >= 6
        if looksLikeCode, let index = items.firstIndex(where: { $0.id == item.id }) { return "Background \(index + 1)" }
        return readable.prefix(1).uppercased() + readable.dropFirst()
    }

    /// Gives a background a name in StageView; an empty name goes back to the file's name.
    func rename(_ item: MediaItem, to name: String) {
        let path = item.url.resolvingSymlinksInPath().path
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customNames[path] = trimmed.isEmpty ? nil : trimmed
    }

    func askToRename(_ item: MediaItem) {
        let alert = NSAlert()
        alert.messageText = "Rename Background"
        alert.informativeText = "The name shows in StageView, on the phone remote and in Stream Deck links. The file keeps its name."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = displayName(item)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn { rename(item, to: field.stringValue) }
    }

    var outputScreen: NSScreen? { screens.first { $0.localizedName == backdropScreenName } }

    var outputScreenID: CGDirectDisplayID? { outputScreen?.displayID }

    /// The backdrop's screen is remembered but isn't connected (yet).
    var backdropWaiting: Bool { backdropScreenName != nil && !backdropOff && outputScreen == nil && screens.count > 1 }

    var prompterScreen: NSScreen? {
        guard let prompterScreenName else { return nil }
        return screens.first { $0.localizedName == prompterScreenName && $0.displayID != outputScreenID }
    }

    var outputAspect: CGFloat {
        guard let frame = outputScreen?.frame, frame.height > 0 else { return 16 / 9 }
        return frame.width / frame.height
    }

    func start() {
        // Keep the Mac and every display (including the TV) awake while StageView is open.
        awakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled, .userInitiated],
            reason: "StageView is showing the backdrop")
        player.actionAtItemEnd = .pause
        player.isMuted = muted
        applyVideoSpeed()
        webOverlays.start()
        previewPlayer.isMuted = true
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            guard let self else { return }
            if !scrubbing { currentTime = time.seconds }
            let total = player.currentItem?.duration.seconds ?? 0
            duration = total.isFinite ? total : 0
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.isPlaying = $0 == .playing }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, (note.object as? AVPlayerItem) === player.currentItem, loopVideo else { return }
            player.seek(to: .zero)
            player.play()
        })
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshScreens()
        })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.setCursorHidden(false)
        })

        observers.append(center.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard (note.object as? NSWindow)?.title == "StageView" else { return }
            self?.keepControlWindowOnControlScreen()
        })
        // The control window opens a moment after launch; check where it landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.keepControlWindowOnControlScreen()
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, handleKey(event) else { return event }
            return nil
        }
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.updateCursor()
        }

        // Menus and Settings read the see-through settings through the show.
        seeThrough.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        seeThrough.onLayoutChange = { [weak self] in self?.updateOutput() }

        load()
        if let path = UserDefaults.standard.string(forKey: "liveFile"),
           let item = items.first(where: { $0.url.resolvingSymlinksInPath().path == path }) {
            selection = item.id
            goLive(item)
        }
        if let path = UserDefaults.standard.string(forKey: "deckFile") {
            // Reopening last time's deck doesn't change the mode StageView was left in.
            openPresentation(URL(fileURLWithPath: path), slide: UserDefaults.standard.integer(forKey: "deckSlide"),
                             switchToPresent: false)
        }
        refreshScreens()
        remote.start()
        agents.start()
    }

    // MARK: Slides

    /// Opens a deck. Keynote files (and PowerPoint files with no PDF beside them) are exported
    /// through Keynote first, which takes a few seconds the first time; the result is cached.
    /// Returns false when the file can't be opened (deckError says why).
    @discardableResult
    func openPresentation(_ url: URL, slide start: Int = 0, switchToPresent: Bool = true) -> Bool {
        _ = url.startAccessingSecurityScopedResource()
        let ext = url.pathExtension.lowercased()
        let base = url.deletingPathExtension()
        let needsKeynote = ext == "key" || (ext == "pptx" && Presentation.sibling(of: base, extension: "pdf") == nil)
        // Notes from a PowerPoint file are read from the file itself; Keynote only adds pictures.
        let pptxNotes = ext == "pptx" ? Presentation.speakerNotes(in: url) : nil

        if needsKeynote, let export = KeynoteDeck.cached(url),
           let deck = Presentation(title: base.lastPathComponent, pdf: export.pdf, notes: pptxNotes ?? export.notes) {
            adopt(deck, from: url, slide: start, switchToPresent: switchToPresent)
            return true
        }
        if needsKeynote, KeynoteDeck.isInstalled {
            deckLoading = url.lastPathComponent
            Task { @MainActor [weak self] in
                do {
                    let export = try await KeynoteDeck.export(url)
                    guard let self else { return }
                    deckLoading = nil
                    if let deck = Presentation(title: base.lastPathComponent, pdf: export.pdf, notes: pptxNotes ?? export.notes) {
                        adopt(deck, from: url, slide: start, switchToPresent: switchToPresent)
                    } else {
                        deckError = "Keynote exported no slides from \(url.lastPathComponent)."
                    }
                } catch {
                    self?.deckLoading = nil
                    self?.deckError = error.localizedDescription
                }
            }
            return true
        }
        if ext == "key" {
            deckError = "Opening Keynote files needs Keynote, which is free on the App Store. Or export the deck as a PDF and open that."
            deckErrorNeedsKeynote = true
            return false
        }
        guard let deck = Presentation(url: url) else {
            deckError = "\(url.lastPathComponent) has no slides or notes StageView can read. Save the deck as a PDF (in PowerPoint: File, Save As, PDF) and open that."
            return false
        }
        adopt(deck, from: url, slide: start, switchToPresent: switchToPresent)
        return true
    }

    private func adopt(_ deck: Presentation, from url: URL, slide start: Int, switchToPresent: Bool) {
        presentation = deck
        UserDefaults.standard.set(url.path, forKey: "deckFile")
        goToSlide(start)
        recentDecks = [url] + recentDecks.filter { $0.path != url.path }.prefix(7)
        UserDefaults.standard.set(recentDecks.map(\.path), forKey: "recentDecks")
        if switchToPresent {
            mode = .present
            monitorMode = .slides
        }
    }

    func closePresentation() {
        presentation = nil
        slide = 0
        UserDefaults.standard.removeObject(forKey: "deckFile")
    }

    func goToSlide(_ index: Int) {
        guard let presentation else { return }
        slide = min(max(index, 0), presentation.count - 1)
        UserDefaults.standard.set(slide, forKey: "deckSlide")
    }

    func stepSlide(_ delta: Int) { goToSlide(slide + delta) }

    // MARK: Library

    func item(id: MediaItem.ID) -> MediaItem? { items.first { $0.id == id } }

    func add(_ urls: [URL]) {
        // Skip files already in the playlist (or repeated in this batch).
        var seen = Set(items.map(\.url.standardizedFileURL.path))
        let new = urls.flatMap(expand)
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
            .compactMap(MediaItem.init(url:))
        items.append(contentsOf: new)
        new.forEach(makeThumbnail)
        if selection == nil { selection = new.first?.id }
    }

    /// Moves an item one place earlier (-1) or later (+1) in the library.
    func move(_ id: MediaItem.ID, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard items.indices.contains(target) else { return }
        items.swapAt(index, target)
    }

    func remove(ids: Set<MediaItem.ID>) {
        if let live, ids.contains(live.id) { clear() }
        items.removeAll { ids.contains($0.id) }
        if let selection, ids.contains(selection) { self.selection = nil }
    }

    // MARK: Output

    func goLive(_ item: MediaItem) {
        live = item
        // Remembered so a restart puts the same background back on the TV.
        UserDefaults.standard.set(item.url.resolvingSymlinksInPath().path, forKey: "liveFile")
        blackout = false
        switch item.kind {
        case .image:
            player.pause()
            player.replaceCurrentItem(with: nil)
            liveImage = item.id == selection ? previewImage : NSImage(contentsOf: item.url)
            currentTime = 0
            duration = 0
        case .video:
            liveImage = nil
            liveVideoOutput = nil
            videoBlur.amount = backgroundBlur
            videoBlur.brightness = backgroundBrightness
            let playerItem = videoBlur.playerItem(for: item.url)
            // The same frames, for the green screen behind the person on camera.
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            playerItem.add(output)
            liveVideoOutput = output
            player.replaceCurrentItem(with: playerItem)
            player.play()
        }
        updateCameraBackground()
    }

    private var liveVideoOutput: AVPlayerItemVideoOutput?

    /// The green-screen background follows the backdrop: the live picture or video, black during
    /// Blackout, and the camera as it is when nothing is live.
    func updateCameraBackground() {
        guard let replacer = camera?.compositor.backgroundReplacer else { return }
        if blackout {
            replacer.setBackground(image: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 9)), video: nil)
        } else if live?.kind == .video, let liveVideoOutput {
            replacer.setBackground(image: nil, video: liveVideoOutput)
        } else if let cgImage = liveImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            var image = CIImage(cgImage: cgImage)
            // Softened like the backdrop itself when Background blur is on.
            if backgroundBlur > 0 {
                let radius = backgroundBlur * 0.04 * image.extent.height
                image = image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: image.extent)
            }
            // Dimmed like the backdrop itself when Background brightness is below 100%.
            image = BackdropDimming.apply(image, brightness: backgroundBrightness)
            replacer.setBackground(image: image, video: nil)
        } else {
            replacer.setBackground(image: nil, video: nil)
        }
    }

    func goLiveSelected() {
        if let item = selectedItem { goLive(item) }
    }

    /// Takes the item after (or before) whatever is live, and selects it.
    func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        let current = items.firstIndex { $0.id == live?.id } ?? (delta > 0 ? -1 : items.count)
        let next = items[min(max(current + delta, 0), items.count - 1)]
        selection = next.id
        goLive(next)
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: "liveFile")
        live = nil
        liveImage = nil
        liveVideoOutput = nil
        player.replaceCurrentItem(with: nil)
        updateCameraBackground()
        currentTime = 0
        duration = 0
    }

    /// `play()` uses the default rate, so looping, restarting and the next video keep the speed.
    private func applyVideoSpeed() {
        player.defaultRate = Float(videoSpeed)
        if player.rate != 0 { player.rate = Float(videoSpeed) }
    }

    func togglePlay() {
        guard player.currentItem != nil else { return }
        if player.rate == 0 {
            if duration > 0, currentTime >= duration - 0.05 { player.seek(to: .zero) }
            player.play()
        } else {
            player.pause()
        }
    }

    func restart() {
        guard player.currentItem != nil else { return }
        seek(to: 0)
        player.play()
    }

    func seek(to seconds: Double) {
        currentTime = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func loadPreview() {
        guard let item = selectedItem else {
            previewImage = nil
            previewPlayer.replaceCurrentItem(with: nil)
            return
        }
        switch item.kind {
        case .image:
            previewPlayer.replaceCurrentItem(with: nil)
            previewImage = NSImage(contentsOf: item.url)
        case .video:
            previewImage = nil
            previewPlayer.replaceCurrentItem(with: AVPlayerItem(url: item.url))
        }
    }

    private func refreshScreens() {
        screens = NSScreen.screens
        updateOutput()
        keepControlWindowOnControlScreen()
    }

    private func updateOutput() {
        // With only one display, the backdrop opens as a normal window so it can't cover the controls.
        let target = backdropOff ? nil : outputScreen ?? (screens.count == 1 ? screens.first : nil)
        if let size = (outputScreen ?? target)?.frame.size { webOverlays.backdropSize = size }
        if let screen = target {
            output.present(on: screen, windowed: screens.count < 2)
        } else {
            output.hide()
        }
        mirror.refresh(prompterChosen: prompterScreenName != nil, prompterScreenID: prompterScreen?.displayID,
                       backdropID: outputScreenID)
        // While the prompter screen mirrors the main screen, the prompter window stays off it;
        // prompterOn is kept, so it comes back when mirroring stops.
        let shown = SeeThroughLogic.showsPrompter(prompterOn: prompterOn, screenAvailable: prompterScreen != nil && camera != nil,
                                                  mirrored: mirror.isMirrored)
        if shown, let screen = prompterScreen {
            prompter.present(on: screen, windowed: false,
                             style: SeeThroughLogic.screenStyle(dimming: seeThrough.dimming, clickThrough: seeThrough.clickThrough,
                                                                hideFromSharing: seeThrough.hideFromSharing))
        } else {
            prompter.hide()
        }
        if canTogglePrompter { prompterHotKey.register() } else { prompterHotKey.unregister() }
        if SeeThroughLogic.needsShortcut(prompterShown: shown, dimming: seeThrough.dimming) {
            clickThroughHotKey.register()
        } else {
            clickThroughHotKey.unregister()
        }
    }

    // MARK: Prompter

    /// From the remote or a Stream Deck key. Returns a note when there was nothing to do.
    func perform(_ command: PrompterCommand) -> String? {
        seeThrough.apply(command)
        if case .ignored(let reason) = command { return reason }
        return nil
    }

    /// Whether the prompter can be shown and hidden from menus (a prompter screen is chosen).
    var canTogglePrompter: Bool { prompterScreenName != nil }

    var prompterToggleTitle: String { prompterOn ? "Hide Prompter" : "Show Prompter" }

    // MARK: Mirroring

    /// Mirror the main screen onto the prompter screen, or stop. Asks first while recording
    /// (screens blink); from the remote while recording it refuses. Returns why it didn't
    /// happen, or nil.
    @discardableResult
    func requestMirror(_ request: MirrorRequest, fromRemote: Bool = false) -> String? {
        mirror.reread()
        switch MirrorLogic.decide(request, status: mirror.status, recording: camera?.isRecording ?? false,
                                  fromRemote: fromRemote) {
        case .nothing:
            return nil
        case .refuse(let reason):
            return reason
        case .proceed(let on):
            return applyMirror(on)
        case .confirm(let on, let message):
            let alert = NSAlert()
            alert.messageText = on ? "Mirror the main screen to the prompter while recording?" : "Stop mirroring while recording?"
            alert.informativeText = message
            alert.addButton(withTitle: on ? "Mirror" : "Stop Mirroring")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? applyMirror(on) : "Cancelled"
        }
    }

    private func applyMirror(_ on: Bool) -> String? {
        // The prompter window leaves the screen before it becomes a mirror.
        if on { prompter.hide() }
        let ok = mirror.apply(on: on)
        // macOS also posts a screen change; re-read now so windows land in the right place.
        refreshScreens()
        return ok ? nil : mirror.lastError
    }

    // MARK: Control window

    private var controlWindow: NSWindow? {
        NSApp.windows.first { $0.title == "StageView" && $0.isVisible }
    }

    /// After a restart macOS can open the control window on the TV or the prompter, where the
    /// backdrop or prompter covers it. Move it back to the control screen (or any free screen).
    func keepControlWindowOnControlScreen() {
        guard let window = controlWindow, let current = window.screen else { return }
        let taken = Set([outputScreen?.localizedName, prompterScreen?.localizedName].compactMap { $0 })
        guard taken.contains(current.localizedName) else {
            if controlScreenName != current.localizedName { controlScreenName = current.localizedName }
            return
        }
        guard let target = screens.first(where: { $0.localizedName == controlScreenName && !taken.contains($0.localizedName) })
                ?? screens.first(where: { !taken.contains($0.localizedName) }) else { return }
        let area = target.visibleFrame
        var frame = window.frame
        frame.size = CGSize(width: min(frame.width, area.width), height: min(frame.height, area.height))
        frame.origin = CGPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2)
        window.setFrame(frame, display: true)
    }

    // MARK: On-camera graphics

    private func scheduleGraphicsUpdate() {
        guard !graphicsUpdateScheduled else { return }
        graphicsUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.graphicsUpdateScheduled = false
            self?.updateProgramGraphics()
        }
    }

    /// Draws the text overlay once per change and hands it to the camera compositor.
    private func updateProgramGraphics() {
        guard let camera else { return }
        guard overlayTarget == .camera, overlayVisible, !(overlayTitle.isEmpty && overlaySubtitle.isEmpty) else {
            camera.compositor.setGraphics(nil)
            return
        }
        let graphics = TextOverlayView(title: overlayTitle, subtitle: overlaySubtitle, style: overlayStyle)
            .frame(width: 1920, height: 1080)
        let image = MainActor.assumeIsolated { () -> CGImage? in
            let renderer = ImageRenderer(content: graphics)
            renderer.scale = 1
            return renderer.cgImage
        }
        if let image { camera.compositor.setGraphics(CIImage(cgImage: image)) }
    }

    // MARK: Cursor & keyboard

    /// macOS only lets the frontmost app hide the cursor, so this works while StageView is active.
    /// Only once it has sat still over the backdrop for a few seconds: any movement brings it
    /// back, so a cursor that wanders onto the TV can always be found again.
    private func updateCursor() {
        let location = NSEvent.mouseLocation
        if location != lastMouseLocation {
            lastMouseLocation = location
            lastMouseMove = .now
        }
        let overOutput = hideCursor && !backdropOff && screens.count > 1 && NSApp.isActive
            && outputScreen?.frame.contains(location) == true
        setCursorHidden(overOutput && Date.now.timeIntervalSince(lastMouseMove) > 3)
    }

    private func setCursorHidden(_ hidden: Bool) {
        guard hidden != cursorHidden else { return }
        hidden ? NSCursor.hide() : NSCursor.unhide()
        cursorHidden = hidden
    }

    /// Single-key shortcuts, handled here rather than in the menu so they never fire while
    /// typing into a text field. Arrow and page keys also cover presentation clickers.
    private func handleKey(_ event: NSEvent) -> Bool {
        if NSApp.keyWindow?.firstResponder is NSText { return false }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 36, 76: goLiveSelected()          // Return, Enter
        // With a deck open, the arrows and clicker move through the slides.
        case 124, 121: arrowsMoveSlides ? stepSlide(1) : step(1)    // →, Page Down
        case 123, 116: arrowsMoveSlides ? stepSlide(-1) : step(-1)  // ←, Page Up
        case 49: togglePlay()                  // Space
        case 126: scripts?.nudge(-8)           // ↑ prompter back a little
        case 125: scripts?.nudge(8)            // ↓ prompter ahead a little
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "b", ".": perform(.blackout(.toggle))
            case "r": restart()
            case "t": overlayVisible.toggle()
            case "p": scripts?.toggle()
            case "[": if let scripts { scripts.speed = max(0.5, scripts.speed - 0.1) }
            case "]": if let scripts { scripts.speed = min(2, scripts.speed + 0.1) }
            default: return false
            }
        }
        return true
    }

    /// In Present mode the arrows and clicker change slides; otherwise they change backgrounds.
    var arrowsMoveSlides: Bool { presentation != nil && mode == .present }

    // MARK: Helpers

    private func expand(_ url: URL) -> [URL] {
        // Sandboxed: files from the open panel or a drop must be explicitly accessed.
        _ = url.startAccessingSecurityScopedResource()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return [url] }
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return contents.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private func makeThumbnail(_ item: MediaItem) {
        let request = QLThumbnailGenerator.Request(
            fileAt: item.url, size: CGSize(width: 320, height: 180), scale: 1,
            representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
            guard let image = rep?.nsImage else { return }
            DispatchQueue.main.async { self?.thumbnails[item.id] = image }
        }
    }

    /// Security-scoped bookmarks, because a sandboxed app loses access to plain paths on relaunch.
    /// Those need a properly signed app; ad-hoc builds (which run unsandboxed) fall back to plain bookmarks.
    private func save() {
        let bookmarks = items.compactMap { item -> Data? in
            (try? item.url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil))
                ?? (try? item.url.bookmarkData())
        }
        if bookmarks.count < items.count {
            NSLog("StageView: could not save %d of %d playlist items", items.count - bookmarks.count, items.count)
        }
        UserDefaults.standard.set(bookmarks, forKey: storeKey)
    }

    private func load() {
        let bookmarks = UserDefaults.standard.array(forKey: storeKey) as? [Data] ?? []
        let urls = bookmarks.compactMap { data -> URL? in
            var isStale = false
            return (try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                             relativeTo: nil, bookmarkDataIsStale: &isStale))
                ?? (try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale))
        }
        urls.forEach { _ = $0.startAccessingSecurityScopedResource() }
        // Adding re-saves the list, which refreshes any stale bookmarks.
        add(urls.filter { FileManager.default.isReadableFile(atPath: $0.path) })
    }
}

/// Blurs live video frame by frame, scaled to the video's height to match the image blur.
/// The amount can change while playing; the compositor reads it for every frame.
final class VideoBlur: @unchecked Sendable {
    private let lock = NSLock()
    private var _amount = 0.0
    private var _brightness = 1.0

    var amount: Double {
        get { lock.withLock { _amount } }
        set { lock.withLock { _amount = newValue } }
    }
    /// 0.2–1, see ShowController.backgroundBrightness.
    var brightness: Double {
        get { lock.withLock { _brightness } }
        set { lock.withLock { _brightness = newValue } }
    }

    func playerItem(for url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = AVMutableVideoComposition(asset: asset) { [self] request in
            let source = request.sourceImage
            let radius = amount * 0.04 * source.extent.height
            var image = source
            if radius >= 0.5 {
                // Clamping first keeps the edges from fading to black.
                image = source.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: source.extent)
            }
            request.finish(with: BackdropDimming.apply(image, brightness: brightness), context: nil)
        }
        return item
    }
}

/// Background brightness for the backdrop: a plain multiply of the colours, so dark areas stay
/// black and nothing shifts hue. 1 leaves the picture untouched.
enum BackdropDimming {
    static let range: ClosedRange<Double> = 0.2...1

    static func clamp(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }

    static func apply(_ image: CIImage, brightness: Double) -> CIImage {
        let b = CGFloat(clamp(brightness))
        guard b < 0.999 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: b, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: b, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ])
    }
}
