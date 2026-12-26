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
        /// The cover still picked for a starred take ("<title> (Cover).jpg"), or why there's none.
        var cover: Cover?
        /// Clean Up's cuts (repeated lines, false starts, asides, long pauses), once looked for.
        var cleanup: Cleanup.Plan?
        /// The trailer planned from the take (its bites, title, end card and music), once opened.
        var trailer: Trailer.Plan?
    }

    /// What `TakeCover` picked for a take, kept in takes.json. A take's `cover` is optional, so
    /// takes.json files from before covers still load.
    struct Cover: Codable, Hashable {
        /// Nil when no frame was good enough (`note` says why).
        var file: URL?
        /// Seconds into the recording (the take's own clock, the same in every file of the take).
        var time: Double?
        var score: Double?
        /// Which of the take's files the still came from, and that file.
        var source: CoverSource
        var sourceFile: URL
        /// Why this frame, and which file it came from, in words.
        var note: String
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
    /// Off by default since 0.20.1: a starred take still has its mistakes in, so finishing it
    /// right away (vertical version and captions included) made files nobody could post.
    /// Starring marks the best take and makes its cover; Finish (the wand) is pressed when ready.
    @Published var autoFinish = ScriptLibrary.loadAutoFinish() {
        didSet { UserDefaults.standard.set(autoFinish, forKey: "autoFinish") }
    }

    /// One-time move to the new default: everyone starts with automatic finishing off in 0.20.1,
    /// and can turn it back on in Settings → Recording → Finishing.
    static func loadAutoFinish(_ defaults: UserDefaults = .standard) -> Bool {
        let migrated = "autoFinishOffByDefault"
        if !defaults.bool(forKey: migrated) {
            defaults.set(false, forKey: "autoFinish")
            defaults.set(true, forKey: migrated)
        }
        return defaults.object(forKey: "autoFinish") as? Bool ?? false
    }
    /// How finished videos sound and look: PodGlue's preset while signed in, or StageView's own.
    @Published var finishingPreset = FinishingPreset.builtIn
    /// The loudness picked in Settings, which always wins over the preset; nil when none was.
    @Published private(set) var loudnessChoice = UserDefaults.standard.object(forKey: "loudnessTarget") as? Double
    /// -14 LUFS for YouTube and social (PodGlue's master target), -16 for podcast audio.
    var loudnessTarget: Double {
        get { loudnessChoice ?? finishingPreset.loudness.targetLufs }
        set {
            loudnessChoice = newValue
            UserDefaults.standard.set(newValue, forKey: "loudnessTarget")
        }
    }
    /// Why a finished file can't be written right now (it's being sent to PodGlue), or nil.
    var finishBlocker: ((URL) -> String?)?

    static var finishedFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView/Finished", isDirectory: true)
    }

    /// The finished file for a script: Movies/StageView/Finished/<title>.mp4. The vertical
    /// version and the cover sit next to it as "<title> (Vertical).mp4" and "<title> (Cover).jpg".
    private func finishedFile(for scriptID: String) -> URL {
        Self.finishedFolder.appendingPathComponent("\(Self.fileSafe(fileTitle(for: scriptID))).mp4")
    }

    /// The title finished files are named after: the script's heading, a PodGlue episode's title,
    /// or the file's name.
    func fileTitle(for scriptID: String) -> String {
        entries.first { $0.id == scriptID }?.fileTitle
            ?? Self.externalTitles[scriptID]
            ?? URL(fileURLWithPath: scriptID).deletingPathExtension().lastPathComponent
    }

    /// Makes the finished version of a take, named after its script, in Movies/StageView/Finished,
    /// then its cover still.
    func finish(_ takeID: Take.ID, in scriptID: String, completion: ((URL?) -> Void)? = nil) {
        guard finishing[takeID] != .working,
              let take = takeLog[scriptID]?.first(where: { $0.id == takeID }) else {
            completion?(nil)
            return
        }
        let output = finishedFile(for: scriptID)
        if let reason = finishBlocker?(output) ?? finishBlocker?(Finishing.verticalFile(for: output)) {
            finishing[takeID] = .failed(reason)
            completion?(nil)
            return
        }
        finishing[takeID] = .working
        let target = loudnessTarget, vertical = vertical, preset = finishingPreset
        // Clean Up's cuts, once they've been looked over (or made automatically on starring).
        let plan = take.cleanup.flatMap { $0.reviewed || $0.automatic ? $0 : nil }
        let cuts = plan?.applied ?? []
        let kept = cuts.isEmpty ? nil : plan?.kept
        let language = prompterScript(for: scriptID)?.languageCode
        Task { @MainActor [weak self] in
            do {
                let result = try await Finishing.finish(take: take.file, to: output, loudnessTarget: target, vertical: vertical,
                                                        kept: kept, language: language, preset: preset)
                // The cover comes from the part that was kept, so it's a moment in the finished
                // video: the trim, in take time, leaving out what Clean Up cut.
                let start = result.trimmedStart, end = result.trimmedStart + result.duration
                let window = kept.map { Cleanup.takeTime(start, kept: $0)...Cleanup.takeTime(end, kept: $0) } ?? start...end
                let cover = await Self.makeCover(for: take.file, finished: output, window: window,
                                                 excluding: cuts.map { $0.start...$0.end })
                guard let self else { return }
                finishing[takeID] = nil
                if let index = takeLog[scriptID]?.firstIndex(where: { $0.id == takeID }) {
                    // Only one take per script owns the finished files.
                    for i in takeLog[scriptID]!.indices {
                        takeLog[scriptID]![i].finished = nil
                        takeLog[scriptID]![i].finishedVertical = nil
                        takeLog[scriptID]![i].cover = nil
                        takeLog[scriptID]![i].cleanup?.finishedCuts = nil
                    }
                    let verticalFile = Finishing.verticalFile(for: output)
                    takeLog[scriptID]![index].finished = result.file
                    takeLog[scriptID]![index].finishedVertical = vertical == .off ? nil : verticalFile
                    takeLog[scriptID]![index].cover = cover
                    if plan != nil { takeLog[scriptID]![index].cleanup?.finishedCuts = cuts.count }
                    saveTakes()
                }
                completion?(result.file)
            } catch {
                self?.finishing[takeID] = .failed(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    /// Takes whose cover is being picked outside Finishing (starred with Finish automatically off).
    private var coversInProgress: Set<Take.ID> = []

    /// Picks the cover for a starred take on its own, when it isn't being finished.
    func makeCover(_ takeID: Take.ID, in scriptID: String) {
        guard !coversInProgress.contains(takeID), finishing[takeID] != .working,
              let take = takeLog[scriptID]?.first(where: { $0.id == takeID }) else { return }
        coversInProgress.insert(takeID)
        let output = finishedFile(for: scriptID)
        Task { @MainActor [weak self] in
            let cover = await Self.makeCover(for: take.file, finished: output, window: nil, excluding: [])
            guard let self else { return }
            coversInProgress.remove(takeID)
            guard var takes = takeLog[scriptID], let index = takes.firstIndex(where: { $0.id == takeID }),
                  takes[index].best else { return }
            for i in takes.indices { takes[i].cover = nil }
            takes[index].cover = cover
            takeLog[scriptID] = takes
            saveTakes()
        }
    }

    /// Off the main thread at utility priority, so it never competes with a recording. Reads
    /// the take's files only. Never throws: a failure is kept as the cover's note.
    private static func makeCover(for take: URL, finished: URL, window: ClosedRange<Double>?,
                                  excluding: [ClosedRange<Double>]) async -> Cover {
        let output = TakeCover.coverURL(forFinished: finished)
        let work = Task.detached(priority: .utility) {
            try await TakeCover.make(take: take, to: output, window: window, excluding: excluding)
        }
        do {
            let result = try await work.value
            NSLog("StageView: cover for %@: %@ (%.1f s)", take.lastPathComponent,
                  result.time.map { String(format: "%.2f s from %@, score %.2f", $0, result.source.label, result.score ?? 0) }
                      ?? "none", result.elapsed)
            return Cover(file: result.file, time: result.time, score: result.score, source: result.source,
                         sourceFile: result.sourceFile, note: result.note)
        } catch {
            NSLog("StageView: couldn't pick a cover for %@: %@", take.lastPathComponent, error.localizedDescription)
            let source = CoverSource.choose(for: take)
            return Cover(file: nil, time: nil, score: nil, source: source.source, sourceFile: source.file,
                         note: "No cover: \(error.localizedDescription)")
        }
    }

    // MARK: Clean Up

    /// Takes whose mistakes are being looked for (listening to the take, then planning).
    @Published private(set) var cleaningUp: Set<Take.ID> = []
    /// The take open in Clean Up, if any.
    @Published var review: CleanupReview?

    /// Whether a take's script can be found for Clean Up: a script in the folder, or the
    /// PodGlue episode that's open.
    func canCleanUp(_ scriptID: String) -> Bool {
        entries.contains { $0.id == scriptID } || external?.id == scriptID
    }

    /// The script a take was read from, as the prompter reads it (headings and notes aren't read).
    func prompterScript(for scriptID: String) -> PrompterScript? {
        if let external, external.id == scriptID { return script }
        guard let entry = entries.first(where: { $0.id == scriptID }),
              let text = try? String(contentsOf: entry.url, encoding: .utf8) else { return nil }
        return PrompterScript(markdown: text, fallbackTitle: entry.url.deletingPathExtension().lastPathComponent)
    }

    /// Opens Clean Up on a take: the cuts already planned for it, or, the first time, listens to
    /// the take and plans them.
    func openCleanup(_ takeID: Take.ID, in scriptID: String) {
        guard let take = takeLog[scriptID]?.first(where: { $0.id == takeID }) else { return }
        let review = CleanupReview(takeID: takeID, scriptID: scriptID, file: take.file, plan: take.cleanup)
        self.review = review
        guard take.cleanup == nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let plan = try await makePlan(for: take, in: scriptID)
                review.plan = plan
                review.state = .ready
            } catch {
                review.state = .failed(error.localizedDescription)
            }
        }
    }

    func closeCleanup() {
        review?.stop()
        review = nil
    }

    /// Keeps the cuts as ticked in Clean Up and finishes the take with them.
    func finishWithCuts(_ review: CleanupReview) {
        guard var plan = review.plan else { return }
        plan.reviewed = true
        plan.automatic = false
        store(plan, for: review.takeID, in: review.scriptID)
        closeCleanup()
        finish(review.takeID, in: review.scriptID)
    }

    /// "Finish a take as soon as I star it": Clean Up first, making every cut it's sure of, then
    /// Finishing. The take then says how many cuts were made, so they can be looked over and
    /// undone. A plan that's been looked over already is used as it is.
    func cleanUpAndFinish(_ takeID: Take.ID, in scriptID: String) {
        guard let take = takeLog[scriptID]?.first(where: { $0.id == takeID }), finishing[takeID] != .working else { return }
        guard take.cleanup?.reviewed != true, canCleanUp(scriptID) else {
            finish(takeID, in: scriptID)
            return
        }
        finishing[takeID] = .working
        Task { @MainActor [weak self] in
            guard let self else { return }
            if var plan = try? await makePlan(for: take, in: scriptID) {
                plan.automatic = true
                store(plan, for: takeID, in: scriptID)
            }
            // Without a plan (no speech found, say), the take is finished as it is.
            finishing[takeID] = nil
            finish(takeID, in: scriptID)
        }
    }

    struct CleanupFailure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Listens to the take (once; the words are kept) and plans its cuts. The listening happens
    /// off the main thread, at utility priority.
    @MainActor
    private func makePlan(for take: Take, in scriptID: String) async throws -> Cleanup.Plan {
        guard #available(macOS 26, *) else { throw CleanupFailure("Clean Up needs macOS 26 or later.") }
        guard let script = prompterScript(for: scriptID), !script.spoken.isEmpty else {
            throw CleanupFailure("This take's script can't be found, so there's nothing to compare it with.")
        }
        cleaningUp.insert(take.id)
        defer { cleaningUp.remove(take.id) }
        let file = take.file, id = take.id, language = script.languageCode
        let heard = Task.detached(priority: .utility) { () -> (words: [Cleanup.Word], duration: Double, levels: Cleanup.Levels) in
            let words = try await CleanupTranscripts.words(for: file, id: id, language: language)
            let asset = AVURLAsset(url: file)
            let levels = try await Cleanup.Levels(samples: Finishing.readMono(asset), sampleRate: Finishing.sampleRate)
            return (words, try await asset.load(.duration).seconds, levels)
        }
        let (words, duration, levels) = try await heard.value
        guard !words.isEmpty else { throw CleanupFailure("No speech was found in this take.") }
        let plan = Cleanup.plan(script: script, words: words, duration: duration, levels: levels)
        store(plan, for: take.id, in: scriptID)
        return plan
    }

    /// The Clean Up plan a trailer is cut from: the one looked over (or made on starring), or one
    /// made now; nil when there's no script to compare the take with.
    @MainActor
    func cleanupForTrailer(_ take: Take, in scriptID: String) async -> Cleanup.Plan? {
        if let plan = take.cleanup { return plan }
        guard canCleanUp(scriptID) else { return nil }
        return try? await makePlan(for: take, in: scriptID)
    }

    private func store(_ plan: Cleanup.Plan, for takeID: Take.ID, in scriptID: String) {
        guard let index = takeLog[scriptID]?.firstIndex(where: { $0.id == takeID }) else { return }
        takeLog[scriptID]![index].cleanup = plan
        saveTakes()
    }

    // MARK: Trailer

    /// The take open in the trailer sheet, if any (TrailerUI.swift).
    @Published var trailerReview: TrailerReview?
    /// Trailers being made right now, or that failed.
    @Published var trailerMaking: [Take.ID: FinishState] = [:]
    var trailerTasks: [Take.ID: Task<Void, Never>] = [:]

    /// Keeps a take's trailer plan in takes.json.
    func storeTrailer(_ plan: Trailer.Plan?, for takeID: Take.ID, in scriptID: String) {
        guard let index = takeLog[scriptID]?.firstIndex(where: { $0.id == takeID }) else { return }
        takeLog[scriptID]![index].trailer = plan
        saveTakes()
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
        // A starred take always gets a cover: with its finished version, or on its own.
        if makeBest {
            if autoFinish { cleanUpAndFinish(takeID, in: scriptID) } else { makeCover(takeID, in: scriptID) }
        }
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

    /// The open episode's script was edited: put the new words on the prompter, at the same place.
    func updateExternal(_ id: String, script fresh: PrompterScript) {
        guard external?.id == id else { return }
        stop()
        script = fresh
        cursor = min(cursor, fresh.spoken.count)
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
        stopTrailers()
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
        takes[index].cover = nil
        // The cuts and the trailer were planned on the take before this part was added.
        takes[index].cleanup = nil
        takes[index].trailer = nil
        takeLog[lastTake.script] = takes
        saveTakes()
        restart()
        if takes[index].best {
            if autoFinish { cleanUpAndFinish(lastTake.take, in: lastTake.script) } else { makeCover(lastTake.take, in: lastTake.script) }
        }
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
