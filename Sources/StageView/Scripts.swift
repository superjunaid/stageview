import AppKit
import AVFoundation
import Speech

/// A folder of scripts (.md, .txt) and the prompter that reads them: pick a script, press
/// Record, and the prompter follows your voice (or scrolls at a set pace) while you read.
final class ScriptLibrary: ObservableObject {
    enum FollowMode: String, CaseIterable {
        case voice, timed
    }

    struct Entry: Identifiable, Hashable {
        let url: URL
        /// The script's # heading, or a readable version of its file name, for the list.
        let title: String
        /// The heading, or the file name as is: what recordings and finished videos are named after.
        let fileTitle: String
        /// Subfolder within the library folder; empty at the top level.
        let folder: String
        let words: Int
        /// Resolved path, so symlinked folders (like /tmp) still match what was saved.
        var id: String { url.resolvingSymlinksInPath().path }
        var minutes: Int { max(1, Int((Double(words) / PrompterScript.wordsPerMinute).rounded(.up))) }
    }

    @Published private(set) var folder: URL?
    @Published private(set) var entries: [Entry] = []
    @Published var selectedID: String? { didSet { if selectedID != oldValue { load() } } }
    @Published private(set) var script: PrompterScript?
    /// Recordings made per script (by path), so finished scripts get a checkmark.
    /// Every recording made from each script (by script path), oldest first.
    @Published private(set) var takeLog: [String: [Take]] = ScriptLibrary.loadTakes()
    /// The take just recorded, so it can be starred straight away (Recording saved bar, remote).
    @Published private(set) var lastTake: (script: String, take: Take.ID)?
    @Published var choosingFolder = false
    /// The script open in the editor sheet, if any (see ScriptEditor.swift).
    @Published var draft: ScriptDraft?
    /// A script that isn't a file in the folder (a PodGlue episode's), when one is open.
    @Published private(set) var external: ExternalScript?

    struct ExternalScript: Equatable {
        /// Takes are kept under this id, like a file's path.
        let id: String
        let title: String
    }

    /// Index of the next word to read.
    @Published private(set) var cursor = 0
    @Published private(set) var running = false
    /// Voice following hasn't recognized the script for a while.
    @Published private(set) var lost = false
    @Published private(set) var listenerMessage: String?
    @Published var mode = FollowMode(rawValue: UserDefaults.standard.string(forKey: "prompterMode") ?? "") ?? .voice {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "prompterMode")
            if running { stop(); start() }
        }
    }
    /// Timed scroll pace, × 150 words a minute.
    @Published var speed = UserDefaults.standard.object(forKey: "prompterSpeed") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(speed, forKey: "prompterSpeed") }
    }
    /// Space on each side of the script, as a share of the width. A narrower column keeps the
    /// reader's eyes near the lens instead of sweeping side to side.
    @Published var textMargin = UserDefaults.standard.object(forKey: "prompterTextMargin") as? Double ?? 0.15 {
        didSet { UserDefaults.standard.set(textMargin, forKey: "prompterTextMargin") }
    }
    @Published var textSize = UserDefaults.standard.object(forKey: "prompterTextSize") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(textSize, forKey: "prompterTextSize") }
    }

    weak var camera: CameraController?
    private var timer: Timer?
    private var timedPosition = 0.0
    private var lastMatch = Date.now
    private var lastHeardTail: [String] = []
    private var listener: AnyObject?  // LiveListener (macOS 26+)
    private var observers: [NSObjectProtocol] = []

    var selected: Entry? { entries.first { $0.id == selectedID } }

    /// The open script's id for takes: a file's path, or an external script's id.
    var currentScriptID: String? { selected?.id ?? external?.id }

    init() {
        if let data = UserDefaults.standard.data(forKey: "scriptFolder") {
            var stale = false
            let url = (try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale))
                ?? (try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale))
            if let url {
                _ = url.startAccessingSecurityScopedResource()
                folder = url
                reload()
                selectedID = UserDefaults.standard.string(forKey: "selectedScript")
                    .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            }
        }
        // Scripts get edited elsewhere; pick up changes whenever StageView comes back to the front.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reload()
        })
    }

    // MARK: Library

    func choose(_ url: URL) {
        _ = url.startAccessingSecurityScopedResource()
        let bookmark = (try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData())
        UserDefaults.standard.set(bookmark, forKey: "scriptFolder")
        folder = url
        selectedID = nil
        reload()
    }

    func reload() {
        guard let folder else { return }
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                   options: [.skipsHiddenFiles, .skipsPackageDescendants])?
            .compactMap { $0 as? URL }
            .filter { ["md", "markdown", "txt"].contains($0.pathExtension.lowercased()) } ?? []
        let root = folder.resolvingSymlinksInPath().path
        entries = files.compactMap { url -> Entry? in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let parsed = PrompterScript(markdown: text, fallbackTitle: url.deletingPathExtension().lastPathComponent)
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            let folderName = parent.hasPrefix(root) ? String(parent.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : ""
            let stem = url.deletingPathExtension().lastPathComponent
            let title = parsed.title == stem ? Self.readableTitle(stem) : parsed.title
            return Entry(url: url, title: title, fileTitle: parsed.title, folder: folderName, words: parsed.spoken.count)
        }
        .sorted {
            if $0.folder != $1.folder { return $0.folder.localizedStandardCompare($1.folder) == .orderedAscending }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        if selectedID != nil, selected == nil { selectedID = nil }
        // Reload the open script too, unless it's being read right now.
        if !running, let selected, script != nil {
            let text = (try? String(contentsOf: selected.url, encoding: .utf8)) ?? ""
            let fresh = PrompterScript(markdown: text, fallbackTitle: selected.url.deletingPathExtension().lastPathComponent)
            if fresh.spoken != script?.spoken { script = fresh; cursor = min(cursor, fresh.spoken.count) }
        }
    }

    func step(_ delta: Int) {
        guard !entries.isEmpty else { return }
        let index = entries.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : entries.count)
        selectedID = entries[min(max(index + delta, 0), entries.count - 1)].id
    }

    // MARK: Takes

    struct Take: Codable, Identifiable, Hashable {
        var id = UUID()
        let file: URL
        let recorded: Date
        /// Longer after Continue This Take joins another part on.
        var duration: TimeInterval
        var best = false
        /// Where the prompter was when the take stopped (a word index), so Continue This Take
        /// picks the script up again on that line.
        var prompterCursor: Int?
        /// The finished version (trimmed, loudness-matched, captioned), once made.
        var finished: URL?
        /// The 9:16 version made alongside it, if any.
        var finishedVertical: URL?
    }

    /// Finishing every best take: one first to check, then the rest after an OK.
    enum Batch: Equatable {
        case pilot(title: String)
        case awaitingApproval(file: URL, remaining: Int)
        case running(done: Int, total: Int)
        case done(finished: Int, failed: Int)
    }

    @Published private(set) var batch: Batch?
    private var batchQueue: [(script: String, take: Take.ID)] = []
    private var batchCounts = (finished: 0, failed: 0, total: 0)
    @Published var vertical = Finishing.Vertical(rawValue: UserDefaults.standard.string(forKey: "verticalVersion") ?? "") ?? .captions {
        didSet { UserDefaults.standard.set(vertical.rawValue, forKey: "verticalVersion") }
    }

    enum FinishState: Equatable {
        case working
        case failed(String)
    }

    /// Takes being finished right now, or that failed to finish.
    @Published private(set) var finishing: [Take.ID: FinishState] = [:]
    @Published var autoFinish = UserDefaults.standard.object(forKey: "autoFinish") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoFinish, forKey: "autoFinish") }
    }
    /// -14 LUFS for YouTube and social (PodGlue's master target), -16 for podcast audio.
    @Published var loudnessTarget = UserDefaults.standard.object(forKey: "loudnessTarget") as? Double ?? -14 {
        didSet { UserDefaults.standard.set(loudnessTarget, forKey: "loudnessTarget") }
    }

    static var finishedFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView/Finished", isDirectory: true)
    }

    /// Makes the finished version of a take, named after its script, in Movies/StageView/Finished.
    func finish(_ takeID: Take.ID, in scriptID: String, completion: ((URL?) -> Void)? = nil) {
        guard finishing[takeID] != .working,
              let take = takeLog[scriptID]?.first(where: { $0.id == takeID }) else {
            completion?(nil)
            return
        }
        let title = entries.first { $0.id == scriptID }?.fileTitle
            ?? Self.externalTitles[scriptID]
            ?? URL(fileURLWithPath: scriptID).deletingPathExtension().lastPathComponent
        let output = Self.finishedFolder.appendingPathComponent("\(Self.fileSafe(title)).mp4")
        finishing[takeID] = .working
        let target = loudnessTarget, vertical = vertical
        Task { @MainActor [weak self] in
            do {
                let result = try await Finishing.finish(take: take.file, to: output, loudnessTarget: target, vertical: vertical)
                guard let self else { return }
                finishing[takeID] = nil
                if let index = takeLog[scriptID]?.firstIndex(where: { $0.id == takeID }) {
                    // Only one take per script owns the finished files.
                    for i in takeLog[scriptID]!.indices {
                        takeLog[scriptID]![i].finished = nil
                        takeLog[scriptID]![i].finishedVertical = nil
                    }
                    let verticalFile = output.deletingLastPathComponent()
                        .appendingPathComponent("\(output.deletingPathExtension().lastPathComponent) (Vertical).mp4")
                    takeLog[scriptID]![index].finished = result.file
                    takeLog[scriptID]![index].finishedVertical = vertical == .off ? nil : verticalFile
                    saveTakes()
                }
                completion?(result.file)
            } catch {
                self?.finishing[takeID] = .failed(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    // MARK: Batch

    /// Best takes that don't have a finished file yet, in library order.
    var unfinishedBestTakes: [(script: String, take: Take.ID)] {
        entries.compactMap { entry in
            guard let best = bestTake(for: entry.id),
                  best.finished.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true else { return nil }
            return (entry.id, best.id)
        }
    }

    /// Finishes one best take and waits for an OK before doing the rest (pilot one before the batch).
    func startBatch() {
        guard batch == nil || isBatchDone else { return }
        batchQueue = unfinishedBestTakes
        batchCounts = (0, 0, batchQueue.count)
        guard let first = batchQueue.first else {
            batch = .done(finished: 0, failed: 0)
            return
        }
        batchQueue.removeFirst()
        batch = .pilot(title: entries.first { $0.id == first.script }?.title ?? "")
        finish(first.take, in: first.script) { [weak self] file in
            guard let self, batch != nil else { return }
            if let file {
                batchCounts.finished += 1
                batch = batchQueue.isEmpty ? .done(finished: 1, failed: 0) : .awaitingApproval(file: file, remaining: batchQueue.count)
            } else {
                batchCounts.failed += 1
                // The first one failed: say so rather than carrying on.
                batch = .done(finished: 0, failed: 1)
                batchQueue = []
            }
        }
    }

    func approveBatch() {
        guard case .awaitingApproval = batch else { return }
        runNextInBatch()
    }

    func stopBatch() {
        batchQueue = []
        if case .running = batch {
            batch = .done(finished: batchCounts.finished, failed: batchCounts.failed)
        } else {
            batch = nil
        }
    }

    func dismissBatch() { if isBatchDone { batch = nil } }

    private var isBatchDone: Bool {
        if case .done = batch { return true }
        return false
    }

    /// One at a time, so a long batch doesn't slow the rest of the studio down.
    private func runNextInBatch() {
        guard !batchQueue.isEmpty else {
            batch = .done(finished: batchCounts.finished, failed: batchCounts.failed)
            return
        }
        let next = batchQueue.removeFirst()
        batch = .running(done: batchCounts.finished + batchCounts.failed, total: batchCounts.total)
        finish(next.take, in: next.script) { [weak self] file in
            guard let self, case .running = batch else { return }
            if file != nil { batchCounts.finished += 1 } else { batchCounts.failed += 1 }
            runNextInBatch()
        }
    }

    /// "01-before-the-podcast-teleprompter" → "Before the podcast": no leading number, no
    /// "teleprompter" or "script" tag, spaces instead of dashes and underscores.
    static func readableTitle(_ stem: String) -> String {
        var name = stem.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
        name = name.replacingOccurrences(of: #"^\s*\d{1,3}(\s+|[.)]\s*)"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"\s+(teleprompter|prompter|script|transcript)$"#, with: "",
                                         options: [.regularExpression, .caseInsensitive])
        name = name.trimmingCharacters(in: .whitespaces)
        guard let first = name.first else { return stem }
        return first.uppercased() + name.dropFirst()
    }

    static func fileSafe(_ title: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        return title.components(separatedBy: unsafe)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " - ")
    }

    /// Takes whose files still exist (deleted recordings drop out).
    func takes(for scriptID: String) -> [Take] {
        (takeLog[scriptID] ?? []).filter { FileManager.default.fileExists(atPath: $0.file.path) }
    }

    func takes(for entry: Entry) -> Int { takes(for: entry.id).count }

    func bestTake(for scriptID: String) -> Take? { takes(for: scriptID).first(where: \.best) }

    /// Stars a take as the script's best (or un-stars it). The file also gets a "Best Take"
    /// Finder tag, so the keepers are easy to find in Finder and Spotlight.
    func toggleBest(_ takeID: Take.ID, in scriptID: String) {
        guard var takes = takeLog[scriptID], let index = takes.firstIndex(where: { $0.id == takeID }) else { return }
        let makeBest = !takes[index].best
        for i in takes.indices {
            let best = makeBest && i == index
            if takes[i].best != best || i == index { Self.tag(takes[i].file, best: best) }
            takes[i].best = best
        }
        takeLog[scriptID] = takes
        saveTakes()
        if makeBest, autoFinish { finish(takeID, in: scriptID) }
    }

    /// Stars the take just recorded (from the Recording saved bar, phone or Stream Deck).
    func markLastTakeBest() {
        guard let lastTake, bestTake(for: lastTake.script)?.id != lastTake.take else { return }
        toggleBest(lastTake.take, in: lastTake.script)
    }

    var lastTakeIsBest: Bool {
        guard let lastTake else { return false }
        return bestTake(for: lastTake.script)?.id == lastTake.take
    }

    func clearTakes(for entry: Entry) {
        for take in takeLog[entry.id] ?? [] where take.best { Self.tag(take.file, best: false) }
        takeLog[entry.id] = nil
        saveTakes()
    }

    private static let bestTag = "Best Take"

    private static func tag(_ file: URL, best: Bool) {
        let url = file as NSURL
        var tags = ((try? url.resourceValues(forKeys: [.tagNamesKey]))?[.tagNamesKey] as? [String]) ?? []
        tags.removeAll { $0 == bestTag }
        if best { tags.append(bestTag) }
        try? url.setResourceValue(tags, forKey: .tagNamesKey)
    }

    private static var takesFile: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("takes.json")
    }

    private static func loadTakes() -> [String: [Take]] {
        guard let data = try? Data(contentsOf: takesFile) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: [Take]].self, from: data)) ?? [:]
    }

    private func saveTakes() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(takeLog).write(to: Self.takesFile, options: .atomic)
    }

    /// Opens a script that doesn't come from the folder (a PodGlue episode's). Choosing a file
    /// in the folder afterwards closes it.
    func open(external: ExternalScript, script: PrompterScript) {
        if selectedID != nil { selectedID = nil }
        stop()
        cursor = 0
        self.external = external
        self.script = script
        var titles = Self.externalTitles
        titles[external.id] = external.title
        UserDefaults.standard.set(titles, forKey: "externalScriptTitles")
    }

    func closeExternal() {
        guard external != nil else { return }
        stop()
        external = nil
        if selectedID == nil { script = nil }
        cursor = 0
    }

    /// Titles of external scripts by id, so their takes finish under the right name later.
    private static var externalTitles: [String: String] {
        UserDefaults.standard.dictionary(forKey: "externalScriptTitles") as? [String: String] ?? [:]
    }

    private func load() {
        stop()
        if selectedID != nil { external = nil }
        UserDefaults.standard.set(selectedID, forKey: "selectedScript")
        cursor = 0
        guard let selected, let text = try? String(contentsOf: selected.url, encoding: .utf8) else {
            script = nil
            return
        }
        script = PrompterScript(markdown: text, fallbackTitle: selected.url.deletingPathExtension().lastPathComponent)
    }

    // MARK: Prompter

    func toggle() { running ? stop() : start() }

    func start() {
        guard !running, let script, !script.spoken.isEmpty else { return }
        if cursor >= script.spoken.count { cursor = 0 }
        running = true
        lost = false
        lastMatch = .now
        lastHeardTail = []
        listenerMessage = nil
        switch mode {
        case .timed:
            timedPosition = Double(cursor)
            var last = Date.now
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = Date.now
                timedPosition += now.timeIntervalSince(last) * PrompterScript.wordsPerMinute / 60 * speed
                last = now
                let whole = min(Int(timedPosition), script.spoken.count)
                if whole != cursor { cursor = whole }
                if whole >= script.spoken.count { stop() }
            }
        case .voice:
            startListening()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                let isLost = Date.now.timeIntervalSince(lastMatch) > 6
                if isLost != lost { lost = isLost }
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        lost = false
        timer?.invalidate()
        timer = nil
        stopListening()
    }

    func restart() {
        lastHeardTail = []
        cursor = 0
        timedPosition = 0
        lastMatch = .now
    }

    /// Moves the reading position by a number of words (keyboard, remote).
    func nudge(_ words: Int) {
        guard let script else { return }
        cursor = min(max(cursor + words, 0), script.spoken.count)
        timedPosition = Double(cursor)
        lastMatch = .now
    }

    /// The prompter was stopped by Pause Recording, and rolls again on Resume.
    private var pausedByRecording = false

    /// A recording started: roll the prompter. A recording ended: count the take and go back to the top.
    /// Continuing the last take picks the script up again at the start of the line it stopped on.
    func recordingStarted(continuing: Bool = false) {
        pausedByRecording = false
        if continuing, let lastTake, lastTake.script == currentScriptID, let script,
           let saved = takeLog[lastTake.script]?.first(where: { $0.id == lastTake.take })?.prompterCursor {
            stop()
            cursor = script.lineStart(for: min(saved, script.spoken.count))
            timedPosition = Double(cursor)
            lastHeardTail = []
        }
        if script != nil, !running { start() }
    }

    /// Pause Recording holds the prompter where it is (voice following and scrolling stop);
    /// Resume rolls it again from the same place.
    func recordingPaused(_ paused: Bool) {
        if paused {
            guard running else { return }
            pausedByRecording = true
            stop()
        } else if pausedByRecording {
            pausedByRecording = false
            start()
        }
    }

    /// A continued take's recording stopped: hold the prompter while the parts join.
    func continueStopped() {
        pausedByRecording = false
        stop()
    }

    /// Continue This Take joined a new part onto the last take: it's longer now, and its
    /// finished version (if any) is out of date.
    func takeContinued(file: URL, duration: TimeInterval) {
        pausedByRecording = false
        stop()
        guard let lastTake, var takes = takeLog[lastTake.script],
              let index = takes.firstIndex(where: { $0.id == lastTake.take && $0.file == file }) else {
            restart()
            return
        }
        takes[index].duration = duration
        takes[index].prompterCursor = cursor
        takes[index].finished = nil
        takes[index].finishedVertical = nil
        takeLog[lastTake.script] = takes
        saveTakes()
        restart()
        if takes[index].best, autoFinish { finish(lastTake.take, in: lastTake.script) }
    }

    func recordingFinished(file: URL?, duration: TimeInterval) {
        pausedByRecording = false
        stop()
        guard let file, let scriptID = currentScriptID else {
            lastTake = nil
            return
        }
        var take = Take(file: file, recorded: .now, duration: duration)
        take.prompterCursor = cursor
        takeLog[scriptID, default: []].append(take)
        lastTake = (scriptID, take.id)
        saveTakes()
        restart()
    }

    /// A name for the recording: the script's title, safe for a file name.
    var recordingName: String? {
        script.map { Self.fileSafe($0.title) }
    }

    // MARK: Listening

    private func heard(_ text: String) {
        guard running, mode == .voice, let script else { return }
        // The recognizer re-sends what it already heard (while you pause, or when it revises a
        // phrase). Those words were matched already; matching them again could only find the
        // same phrase later in the script and jump there.
        let latest = Array(PrompterScript.spokenWords(text).suffix(6))
        guard latest != lastHeardTail else { return }
        lastHeardTail = latest
        let result = script.advance(from: cursor, heard: text)
        if result.matched {
            lastMatch = .now
            if lost { lost = false }
            cursor = result.cursor
            if cursor >= script.spoken.count { stop() }
        }
    }

    private func startListening() {
        guard #available(macOS 26, *) else {
            listenerMessage = "Voice following needs macOS 26. Use Timed instead."
            return
        }
        guard let camera else { return }
        let live = LiveListener(language: script?.languageCode) { [weak self] text in
            DispatchQueue.main.async { self?.heard(text) }
        }
        listener = live
        camera.activate()  // The microphone comes through the camera session.
        camera.setAudioTap { live.append($0) }
        Task { @MainActor [weak self] in
            do {
                try await live.start()
            } catch {
                self?.listenerMessage = "Voice following couldn't start: \(error.localizedDescription)"
            }
        }
    }

    private func stopListening() {
        guard listener != nil else { return }
        camera?.setAudioTap(nil)
        camera?.deactivate()
        if #available(macOS 26, *), let live = listener as? LiveListener {
            Task { await live.stop() }
        }
        listener = nil
    }
}

/// Used only on the main thread; the speech listener hops back to main before touching it.
extension ScriptLibrary: @unchecked Sendable {}

/// Streams microphone audio into Apple's on-device speech recognizer and reports what's been
/// said so far (the last few dozen words), including words still being recognized.
@available(macOS 26, *)
final class LiveListener: @unchecked Sendable {
    private let onText: @Sendable (String) -> Void
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?

    /// The script's language ("ar"), or nil for the Mac's own language.
    private let language: String?

    init(language: String? = nil, onText: @escaping @Sendable (String) -> Void) {
        self.language = language
        self.onText = onText
    }

    struct UnsupportedLanguage: LocalizedError {
        var errorDescription: String? { "this Mac's speech recognition doesn't support the script's language. Use Timed instead" }
    }

    func start() async throws {
        // English and most languages use the transcription model. Arabic isn't in it, so an
        // Arabic script is heard with the dictation model, which has Arabic, whatever
        // language the Mac itself is set to.
        let module: any SpeechModule
        let results: AsyncThrowingStream<(text: String, isFinal: Bool), Error>
        if let language, await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) == nil {
            guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else {
                throw UnsupportedLanguage()
            }
            let dictation = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
            module = dictation
            results = Self.texts(dictation.results.map { (String($0.text.characters), $0.isFinal) })
        } else {
            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.map { Locale(identifier: $0) } ?? .current)
                ?? Locale(identifier: "en-US")
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            module = transcriber
            results = Self.texts(transcriber.results.map { (String($0.text.characters), $0.isFinal) })
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [module])
        lock.withLock {
            self.targetFormat = format
            self.continuation = continuation
            self.analyzer = analyzer
        }
        let onText = onText
        resultsTask = Task {
            var settled: [String] = []
            do {
                for try await result in results {
                    if result.isFinal {
                        settled = Array((settled + result.text.split(separator: " ").map(String.init)).suffix(40))
                        onText(settled.joined(separator: " "))
                    } else {
                        onText((settled + [result.text]).joined(separator: " "))
                    }
                }
            } catch {}
        }
        try await analyzer.start(inputSequence: stream)
    }

    /// Either model's results, as plain text and whether it's settled.
    private static func texts<S: AsyncSequence & Sendable>(_ sequence: S) -> AsyncThrowingStream<(text: String, isFinal: Bool), Error>
    where S.Element == (String, Bool) {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await (text, isFinal) in sequence { continuation.yield((text, isFinal)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Called on the capture queue with mono float PCM from the microphone.
    func append(_ sample: CMSampleBuffer) {
        guard let (continuation, target) = lock.withLock({ () -> (AsyncStream<AnalyzerInput>.Continuation, AVAudioFormat?)? in
            self.continuation.map { ($0, targetFormat) }
        }), let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let source = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames) else { return }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                           into: input.mutableAudioBufferList) == noErr else { return }
        guard let target, target != source else {
            continuation.yield(AnalyzerInput(buffer: input))
            return
        }
        if converter == nil || converterSource != source {
            converter = AVAudioConverter(from: source, to: target)
            converterSource = source
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(frames) * target.sampleRate / source.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if error == nil, output.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: output)) }
    }

    func stop() async {
        let (continuation, analyzer) = lock.withLock { () -> (AsyncStream<AnalyzerInput>.Continuation?, SpeechAnalyzer?) in
            defer {
                self.continuation = nil
                self.analyzer = nil
            }
            return (self.continuation, self.analyzer)
        }
        continuation?.finish()
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
    }
}
