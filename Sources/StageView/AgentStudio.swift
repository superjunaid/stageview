import Foundation
import StageViewAgent

/// StudioControl with the real controllers: each tool does what the matching button, menu item
/// or remote action does, through the same methods.
@MainActor
final class LiveStudio: StudioControl {
    private unowned let show: ShowController

    init(show: ShowController) {
        self.show = show
    }

    private var camera: CameraController? { show.camera }
    private var scriptLibrary: ScriptLibrary? { show.scripts }
    private var podglue: PodGlueStudio? { show.podglue }

    private func requireCamera() throws -> CameraController {
        guard let camera else { throw StudioRefusal("The camera isn't ready yet.") }
        return camera
    }

    private func requireScripts() throws -> ScriptLibrary {
        guard let scriptLibrary else { throw StudioRefusal("The prompter isn't ready yet.") }
        return scriptLibrary
    }

    // MARK: Status

    func status() -> StudioStatus {
        let backdropState: String = switch show.backdropStatus {
        case .off: "off"
        case .waiting: "waiting"
        case .blackout: "blackout"
        case .live: "live"
        case .empty: "empty"
        }
        let scripts = scriptLibrary
        let script = scripts?.script
        let words = script?.spoken.count ?? 0
        let cursor = scripts?.cursor ?? 0
        let elapsed = camera?.clock?.elapsed(at: .now)
        let look = camera?.pictureLook
        let signal = camera?.signal
        let level = signal?.level ?? .good
        let lastTakeFile = camera?.lastRecording
        let overlays = show.webOverlays
        var episode: StudioStatus.PodGlue.Episode?
        if let podglue, podglue.openEpisodeID != nil, let open = podglue.episode {
            episode = .init(id: open.id, title: open.title, stage: open.stage)
        }
        let send: String? = lastTakeFile.flatMap { podglue?.sends[$0] }.map {
            switch $0 {
            case .sending(let fraction): "sending \(Int(fraction * 100))%"
            case .sent(_, let message): "sent: \(message)"
            case .failed(let reason): "failed: \(reason)"
            }
        }
        return StudioStatus(
            mode: show.mode.rawValue,
            backdrop: .init(state: backdropState, live: show.live.map(show.displayName), liveID: show.live?.id.uuidString,
                            kind: show.live?.kind.rawValue, blackout: show.blackout),
            recording: .init(recording: camera?.isRecording ?? false, paused: camera?.isPaused ?? false,
                             countdown: camera?.countdown,
                             elapsedSeconds: elapsed.map { Int($0) },
                             elapsed: elapsed.map(RecordingClock.format),
                             lastTake: lastTakeFile?.lastPathComponent,
                             lastTakeStarred: scripts?.lastTakeIsBest ?? false,
                             canContinueLastTake: camera?.continuable != nil && camera?.isRecording == false),
            prompter: .init(script: script?.title, scriptID: scripts?.currentScriptID,
                            source: script == nil ? nil : (scripts?.external == nil ? "folder" : "podglue"),
                            running: scripts?.running ?? false, position: cursor, words: words,
                            percent: words == 0 ? 0 : min(100, cursor * 100 / words),
                            shown: show.prompterOn, clickThrough: show.seeThrough.clickThrough,
                            following: scripts?.mode.rawValue ?? "voice"),
            slides: show.presentation.map { .init(deck: $0.title, slide: show.slide + 1, count: $0.count) },
            look: .init(on: look?.enabled ?? false, look: Self.lookName(look)),
            lowerThird: .init(visible: show.overlayVisible, title: show.overlayTitle, subtitle: show.overlaySubtitle),
            webOverlays: .init(on: overlays.allOn, items: overlays.overlays.map { overlay in
                let status = overlays.status(of: overlay)
                return .init(name: overlay.name, enabled: overlay.enabled, showing: overlays.allOn && status == .live,
                             status: RemoteServer.statusName(status))
            }),
            signal: .init(level: Self.levelName(level), dot: Self.dot(level), summary: level.summary,
                          detail: level == .good ? nil : signal?.cause?.explanation ?? signal?.warnings.first,
                          camera: signal?.deviceName),
            podglue: .init(available: podglue.map { $0.account != .unavailable } ?? false,
                           signedIn: podglue?.isSignedIn ?? false, episode: episode,
                           lastTakeSendable: lastTakeFile.flatMap { podglue?.recording(for: $0) } != nil,
                           send: send))
    }

    static func lookName(_ look: PictureLook?) -> String {
        guard let look, look.enabled else { return "off" }
        return switch look.preset {
        case .natural: "natural"
        case .broadcast: "broadcast"
        case .warmStudio: "warm_studio"
        case .vibrant: "vibrant"
        case .custom: "custom"
        }
    }

    static func levelName(_ level: SignalLevel) -> String {
        switch level {
        case .good: "good"
        case .warning: "warning"
        case .bad: "bad"
        }
    }

    static func dot(_ level: SignalLevel) -> String {
        switch level {
        case .good: "green"
        case .warning: "amber"
        case .bad: "red"
        }
    }

    func setMode(_ mode: ShowController.Mode) {
        if show.mode != mode { show.mode = mode }
    }

    // MARK: Recording

    func startRecording() throws -> String? {
        let camera = try requireCamera()
        if camera.isRecording { throw StudioRefusal("Already recording.") }
        if camera.countdown != nil { return "The countdown is already running." }
        if camera.joining { throw StudioRefusal("The last take is still being joined. Try again in a moment.") }
        camera.toggleRecording()
        return camera.countdown != nil ? "Recording starts after the countdown." : nil
    }

    func stopRecording() throws -> String? {
        let camera = try requireCamera()
        if camera.countdown != nil {
            camera.toggleRecording()  // cancels the countdown
            return "Cancelled the countdown; nothing was recorded."
        }
        guard camera.isRecording else { throw StudioRefusal("Nothing is recording.") }
        camera.stopRecording()
        return nil
    }

    func setRecordingPaused(_ paused: Bool) throws {
        let camera = try requireCamera()
        guard camera.isRecording else { throw StudioRefusal("Nothing is recording, so there's nothing to \(paused ? "pause" : "resume").") }
        if camera.isPaused == paused { throw StudioRefusal(paused ? "The recording is already paused." : "The recording isn't paused.") }
        camera.pauseRequest(paused ? .on : .off)
    }

    func continueLastTake() throws {
        let camera = try requireCamera()
        if camera.isRecording || camera.countdown != nil { throw StudioRefusal("Stop the current recording first.") }
        guard camera.continuable != nil else { throw StudioRefusal("There's no take to continue yet.") }
        camera.continueLastTake()
        if camera.countdown == nil, !camera.isRecording {
            throw StudioRefusal(camera.takeNote ?? "The last take can't be continued now.")
        }
    }

    func starBestTake() throws {
        let scripts = try requireScripts()
        guard scripts.lastTake != nil else { throw StudioRefusal("No take has been recorded from a script yet.") }
        if scripts.lastTakeIsBest { throw StudioRefusal("The last take is already the best take.") }
        scripts.markLastTakeBest()
    }

    // MARK: Prompter

    func scripts() throws -> [ScriptListing] {
        let scripts = try requireScripts()
        guard scripts.folder != nil else {
            throw StudioRefusal("No script folder is chosen. Choose one in Record mode (Scripts), or load a PodGlue episode.")
        }
        return scripts.entries.map {
            ScriptListing(id: $0.id, title: $0.title, folder: $0.folder, words: $0.words, minutes: $0.minutes,
                          takes: scripts.takes(for: $0), open: $0.id == scripts.selectedID)
        }
    }

    func takeCovers() throws -> [TakeCoverListing] {
        let scripts = try requireScripts()
        let formatter = ISO8601DateFormatter()
        return scripts.takeLog.flatMap { scriptID, takes in
            takes.filter(\.best).map { take in
                TakeCoverListing(script: scripts.fileTitle(for: scriptID), take: take.file.lastPathComponent,
                                 recorded: formatter.string(from: take.recorded), cover: take.cover?.file?.path,
                                 time: take.cover?.time, score: take.cover?.score, source: take.cover?.source.rawValue,
                                 sourceFile: take.cover?.sourceFile.lastPathComponent, note: take.cover?.note)
            }
        }
        .sorted { $0.recorded > $1.recorded }
    }

    func takeTrailers() throws -> [TakeTrailerListing] {
        let scripts = try requireScripts()
        let formatter = ISO8601DateFormatter()
        return scripts.takeLog.flatMap { scriptID, takes in
            takes.compactMap { take -> TakeTrailerListing? in
                guard let plan = take.trailer else { return nil }
                return TakeTrailerListing(
                    script: scripts.fileTitle(for: scriptID), take: take.file.lastPathComponent,
                    recorded: formatter.string(from: take.recorded), title: plan.title, titleFromModel: plan.titleFromModel,
                    length: plan.length.rawValue, total: plan.total, endCardText: plan.endCardText,
                    music: plan.music?.lastPathComponent, warnings: plan.warnings,
                    made: (plan.made ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.lastPathComponent),
                    bites: plan.bites.map {
                        .init(role: $0.role.rawValue, start: $0.start, end: $0.end, text: $0.text, alternatives: $0.alternatives.count)
                    })
            }
        }
        .sorted { $0.recorded > $1.recorded }
    }

    func takeCleanups() throws -> [TakeCleanupListing] {
        let scripts = try requireScripts()
        let formatter = ISO8601DateFormatter()
        return scripts.takeLog.flatMap { scriptID, takes in
            takes.compactMap { take -> TakeCleanupListing? in
                guard let plan = take.cleanup else { return nil }
                return TakeCleanupListing(
                    script: scripts.fileTitle(for: scriptID), take: take.file.lastPathComponent,
                    recorded: formatter.string(from: take.recorded), summary: plan.summary, reviewed: plan.reviewed,
                    automatic: plan.automatic, finishedCuts: take.finished == nil ? nil : plan.finishedCuts, note: plan.note,
                    cuts: plan.cuts.map {
                        .init(start: $0.start, end: $0.end, kind: $0.kind.rawValue, reason: $0.reason,
                              confidence: $0.confidence, removed: $0.removed, cut: $0.apply)
                    })
            }
        }
        .sorted { $0.recorded > $1.recorded }
    }

    func loadScript(id: String) throws {
        let scripts = try requireScripts()
        if camera?.isRecording == true { throw StudioRefusal("Stop the recording before changing the script.") }
        scripts.selectedID = id
    }

    func rehearse(_ running: Bool) throws {
        let scripts = try requireScripts()
        guard let script = scripts.script, !script.spoken.isEmpty else { throw StudioRefusal("No script is open in the prompter.") }
        if running { scripts.start() } else { scripts.stop() }
    }

    func restartScript() throws {
        let scripts = try requireScripts()
        guard scripts.script != nil else { throw StudioRefusal("No script is open in the prompter.") }
        scripts.restart()
    }

    func setPrompterShown(_ shown: Bool) throws -> String? {
        show.prompterOn = shown
        return show.canTogglePrompter ? nil
            : "No prompter screen is chosen (Settings → Screens), so this takes effect once one is."
    }

    func setClickThrough(_ on: Bool) throws {
        if let reason = show.perform(.clickThrough(on ? .on : .off)) { throw StudioRefusal(reason) }
    }

    // MARK: Backdrop

    func backgrounds() -> [BackgroundListing] {
        show.items.map {
            BackgroundListing(id: $0.id.uuidString, name: show.displayName($0), file: $0.name, kind: $0.kind.rawValue,
                              live: $0.id == show.live?.id)
        }
    }

    func goLive(id: String) throws {
        guard let uuid = UUID(uuidString: id), let item = show.item(id: uuid) else {
            throw StudioRefusal("That background isn't in the library any more.")
        }
        show.selection = item.id
        show.goLive(item)
    }

    func stepBackground(_ delta: Int) throws {
        guard !show.items.isEmpty else { throw StudioRefusal("The library has no backgrounds.") }
        show.step(delta)
    }

    func setBlackout(_ on: Bool) { show.perform(.blackout(on ? .on : .off)) }

    func clearBackdrop() { show.perform(.clear) }

    func stepSlide(_ delta: Int) throws {
        guard let deck = show.presentation else { throw StudioRefusal("No deck is open. Open one in Present mode.") }
        let target = show.slide + delta
        guard target >= 0, target < deck.count else {
            throw StudioRefusal(delta > 0 ? "Already on the last slide." : "Already on the first slide.")
        }
        show.stepSlide(delta)
    }

    // MARK: Look, lower third, overlays

    func setLook(_ preset: LookPreset?) throws {
        let look = try requireCamera().pictureLook
        if let preset {
            look.choose(preset)
            look.enabled = true
        } else {
            look.enabled = false
        }
    }

    func setLowerThird(title: String?, subtitle: String?, visible: Bool) {
        if let title { show.overlayTitle = title }
        if let subtitle { show.overlaySubtitle = subtitle }
        show.overlayVisible = visible
    }

    func overlays(_ command: WebOverlayCommand) throws {
        if case .one = command, show.webOverlays.overlays.isEmpty {
            throw StudioRefusal("No web overlays are set up (Settings → Overlays).")
        }
        if let reason = show.webOverlays.apply(command) { throw StudioRefusal(reason) }
    }

    // MARK: PodGlue

    func requirePodGlue() throws {
        guard let podglue, podglue.account != .unavailable else { throw StudioRefusal("PodGlue isn't available in this StageView.") }
        guard podglue.isSignedIn else { throw StudioRefusal("StageView isn't signed in to PodGlue. Sign in in Settings → PodGlue.") }
    }

    var chosenShowID: String? { podglue?.showID }

    func shows() async throws -> [PodGlueShow] {
        try requirePodGlue()
        return try await podglue!.fetchShows()
    }

    func episodes(show: String, stage: String?, query: String?) async throws -> [PodGlueEpisodeSummary] {
        try requirePodGlue()
        return try await podglue!.fetchEpisodes(show: show, stage: stage, query: query)
    }

    func episode(id: String) async throws -> PodGlueEpisode {
        try requirePodGlue()
        return try await podglue!.fetchEpisode(id)
    }

    func openEpisode(_ summary: PodGlueEpisodeSummary) async throws -> String? {
        try requirePodGlue()
        if camera?.isRecording == true { throw StudioRefusal("Stop the recording before changing the script.") }
        guard let podglue, let task = podglue.open(summary) else { throw StudioRefusal("Couldn't open the episode.") }
        await task.value
        if podglue.openEpisodeID != summary.id {
            throw StudioRefusal(podglue.episodeMessage ?? "Couldn't open \(summary.title).")
        }
        // The Scripts list shows PodGlue, as if the episode had been picked there.
        if podglue.source != .podglue { podglue.source = .podglue }
        return podglue.episodeMessage
    }

    func sendLastTake() throws -> String {
        try requirePodGlue()
        let camera = try requireCamera()
        if camera.isRecording || camera.countdown != nil {
            throw StudioRefusal("Wait until the recording has stopped before sending a take.")
        }
        guard let file = camera.lastRecording else { throw StudioRefusal("Nothing has been recorded yet.") }
        guard let podglue, let recording = podglue.recording(for: file) else {
            throw StudioRefusal("The last take wasn't recorded with a PodGlue episode open, so there's nowhere to send it. Load an episode's script, record, then send.")
        }
        if podglue.isSending(file) { throw StudioRefusal("This take is already being sent.") }
        if case .sent = podglue.sends[file] { throw StudioRefusal("This take has already been sent to \(recording.episodeTitle).") }
        podglue.send(file)
        return recording.episodeTitle
    }
}
