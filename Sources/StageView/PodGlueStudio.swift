import AppKit

/// Keeps the PodGlue sign-in: hands out access tokens, refreshing them one at a time, and
/// forgets them on sign out or when PodGlue stops accepting the refresh token.
actor PodGlueTokenManager: PodGlueTokenProvider {
    private let store: PodGlueTokenStore
    private let oauth: PodGlueOAuth
    private var refreshing: Task<PodGlueTokens, Error>?
    /// Called when the sign-in ended on PodGlue's side (revoked, expired).
    private var onEnded: (@Sendable () -> Void)?

    init(store: PodGlueTokenStore, oauth: PodGlueOAuth) {
        self.store = store
        self.oauth = oauth
    }

    func setOnEnded(_ handler: @escaping @Sendable () -> Void) { onEnded = handler }

    func current() -> PodGlueTokens? { store.load() }

    func signIn(code: String, verifier: String) async throws -> PodGlueTokens {
        let tokens = try await oauth.exchange(code: code, verifier: verifier)
        store.save(tokens)
        return tokens
    }

    func signOut() {
        refreshing?.cancel()
        refreshing = nil
        store.clear()
    }

    func signInEnded() {
        refreshing?.cancel()
        refreshing = nil
        guard store.load() != nil else { return }
        store.clear()
        onEnded?()
    }

    func accessToken(forceRefresh: Bool) async throws -> String {
        guard let tokens = store.load() else { throw PodGlueError.notSignedIn }
        if !forceRefresh, !tokens.expiresSoon() { return tokens.accessToken }
        if let refreshing { return try await refreshing.value.accessToken }
        let oauth = self.oauth
        let task = Task { try await oauth.refresh(tokens) }
        refreshing = task
        defer { refreshing = nil }
        do {
            let fresh = try await task.value
            store.save(fresh)
            return fresh.accessToken
        } catch PodGlueOAuth.Failure.expired {
            store.clear()
            onEnded?()
            throw PodGlueOAuth.Failure.expired
        }
    }
}

/// StageView's side of PodGlue: the sign-in, the show and episode picker for Scripts, the
/// guest's lower third, and "Send to PodGlue". With no client id set (or signed out) it stays
/// quiet: no Keychain reads without a client id, and no network calls at all.
final class PodGlueStudio: ObservableObject {
    enum Account: Equatable {
        /// No client id in this build: PodGlue isn't offered yet.
        case unavailable
        case signedOut
        case signingIn
        case signedIn(email: String?)
    }

    enum Source: String { case folder, podglue }

    enum SendState: Equatable {
        case sending(Double)
        case sent(stage: String?, message: String)
        case failed(String)
    }

    /// A recording made while a PodGlue episode was open, ready to send to it.
    struct Recording: Equatable {
        let file: URL
        let duration: TimeInterval
        let episodeID: String
        let episodeTitle: String
    }

    let config: PodGlueConfig
    @Published private(set) var account: Account
    /// Why signing in didn't work, or that it ended.
    @Published var accountMessage: String?

    /// Scripts tab: the folder or PodGlue. Only matters while signed in.
    @Published var source = Source(rawValue: UserDefaults.standard.string(forKey: "scriptSource") ?? "") ?? .folder {
        didSet {
            UserDefaults.standard.set(source.rawValue, forKey: "scriptSource")
            if usingPodGlue, shows.isEmpty { loadShows() }
        }
    }
    @Published private(set) var shows: [PodGlueShow] = []
    @Published var showID: String? = UserDefaults.standard.string(forKey: "podglueShow") {
        didSet {
            guard showID != oldValue else { return }
            UserDefaults.standard.set(showID, forKey: "podglueShow")
            loadEpisodes()
        }
    }
    @Published var search = ""
    @Published private(set) var episodes: [PodGlueEpisodeSummary] = []
    /// Where the next page starts; nil once the last page is in.
    @Published private(set) var nextOffset: Int?
    @Published private(set) var loadingList = false
    @Published private(set) var listMessage: String?

    /// The episode open in the prompter, and its guest.
    @Published var episode: PodGlueEpisode?
    @Published private(set) var guest: PodGlueGuestCard?
    @Published private(set) var loadingEpisodeID: String?
    @Published var episodeMessage: String?
    /// The guest's photo, once it's loaded.
    @Published private(set) var guestPhoto: NSImage?
    /// The episode's notes shown in full rather than the first lines.
    @Published var showsAllNotes = false

    // The open episode's takes in PodGlue, and choosing its video (PodGlueTakes.swift).
    @Published var takes: [PodGlueTake] = []
    var takesEpisodeID: String?
    @Published var loadingTakes = false
    @Published var takesMessage: String?
    /// Waiting for a yes before replacing the episode's video.
    @Published var videoChoice: VideoChoice?
    @Published var choosingTakeID: String?
    @Published var videoNote: VideoNote?

    // Editing the open episode's script (PodGlueScriptEditor.swift).
    /// The script as PodGlue has it, or nil when the episode has none yet.
    @Published var episodeScript: PodGlueEpisodeScript?
    /// The script open in the editor. It outlives a sign-out: what was typed is never dropped.
    @Published var scriptDraft: PodGlueScriptDraft?
    /// An episode to open in the editor as soon as its script is in.
    var editWhenOpen: String?
    /// A saved edit that's waiting for a recording to end before it goes on the prompter.
    var scriptWaiting = false

    /// When each finished cut that was sent was written, so a newer one can be sent too.
    var sentVersions: [URL: Date] = [:]

    // What happened to each sent recording (PodGlueTakes.swift).
    @Published var sentTakes: [URL: SentTake] = [:]
    var visibleRecordings: Set<URL> = []
    var watchers: [URL: Task<Void, Never>] = [:]
    /// Seconds before asking again how a take is getting on: 5, 10, 20, 40, then every minute.
    var watchDelay: (Int) -> TimeInterval = { min(60, 5 * pow(2, Double($0 - 1))) }
    /// Whether the camera is recording (nothing is asked of PodGlue meanwhile).
    var recordingInProgress: () -> Bool = { false }

    /// Settings: "Last take: move to Post-Prod" starts ticked at Send. Off by default.
    @Published var lastTakeMovesStage = UserDefaults.standard.bool(forKey: "podglueLastTakeMoves") {
        didSet { UserDefaults.standard.set(lastTakeMovesStage, forKey: "podglueLastTakeMoves") }
    }
    /// What was ticked for one recording, over the setting.
    @Published private var lastTakeChoices: [URL: Bool] = [:]

    /// Sends by recording file.
    @Published var sends: [URL: SendState] = [:]
    /// Unfinished and recent sends, for Settings → PodGlue.
    @Published private(set) var jobs: [PodGlueUploadJob] = []
    private var recordings: [URL: Recording] = [:]
    private var recordingEpisode: (id: String, title: String)?
    private var tasks: [PodGlueUploadJob.ID: Task<Void, Never>] = [:]

    weak var scripts: ScriptLibrary?
    /// Reads and writes the lower third's title and subtitle (ShowController).
    var lowerThird: (get: () -> LowerThirdPrefill.Text, set: (LowerThirdPrefill.Text) -> Void)?
    private var lastPrefill: LowerThirdPrefill.Text?

    private let tokenManager: PodGlueTokenManager?
    private let oauth: PodGlueOAuth
    let api: PodGlueAPI?
    private let session: URLSession
    private let uploader: PodGlueUploader?
    let uploadStore: PodGlueUploadStore
    /// Where the last good finishing preset is kept.
    let defaults: UserDefaults
    private let browser = PodGlueBrowserSignIn()

    init(config: PodGlueConfig = .current,
         tokenStore: @autoclosure () -> PodGlueTokenStore = KeychainTokenStore(),
         session: URLSession = .shared,
         uploadStore: PodGlueUploadStore = PodGlueUploadStore(),
         defaults: UserDefaults = .standard) {
        self.config = config
        self.defaults = defaults
        self.oauth = PodGlueOAuth(config: config, session: session)
        self.uploadStore = uploadStore
        self.session = session
        guard config.isConfigured else {
            account = .unavailable
            tokenManager = nil
            api = nil
            uploader = nil
            return
        }
        let store = tokenStore()
        let manager = PodGlueTokenManager(store: store, oauth: oauth)
        tokenManager = manager
        let api = PodGlueAPI(config: config, session: session, tokens: manager)
        self.api = api
        uploader = PodGlueUploader(api: api, storage: session)
        if let tokens = store.load() {
            account = .signedIn(email: tokens.email)
        } else {
            account = .signedOut
        }
        Task { [weak self] in
            await manager.setOnEnded { [weak self] in
                Task { @MainActor in self?.signInEnded() }
            }
        }
    }

    var isSignedIn: Bool {
        if case .signedIn = account { return true }
        return false
    }

    /// The Scripts tab shows PodGlue episodes rather than the folder.
    var usingPodGlue: Bool { isSignedIn && source == .podglue }

    /// Call once the app is up: carries on with sends that were cut short.
    func start() {
        guard isSignedIn else { return }
        resumeUnfinishedSends()
        loadFinishingPreset()
    }

    // MARK: Sign in

    func signIn() {
        guard config.isConfigured, let tokenManager, account == .signedOut else { return }
        account = .signingIn
        accountMessage = nil
        let pkce = PKCE.generate()
        let state = PKCE.randomString(bytes: 16)
        let url = oauth.authorizeURL(pkce: pkce, state: state)
        let oauth = self.oauth
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let callback = try await browser.start(url: url, callbackScheme: config.redirectScheme)
                let code = try oauth.code(fromCallback: callback, expectedState: state)
                let tokens = try await tokenManager.signIn(code: code, verifier: pkce.verifier)
                account = .signedIn(email: tokens.email)
                if source == .podglue { loadShows() }
                resumeUnfinishedSends()
                loadFinishingPreset()
            } catch PodGlueOAuth.Failure.cancelled {
                account = .signedOut
            } catch {
                account = .signedOut
                accountMessage = error.localizedDescription
            }
        }
    }

    func signOut() {
        guard let tokenManager else { return }
        Task { await tokenManager.signOut() }
        forgetSession()
        account = .signedOut
        accountMessage = nil
    }

    private func signInEnded() {
        guard isSignedIn else { return }
        forgetSession()
        account = .signedOut
        accountMessage = PodGlueOAuth.Failure.expired.errorDescription
    }

    /// Everything tied to the account: lists, the open episode, sends in progress.
    private func forgetSession() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        uploadStore.removeAll()
        jobs = []
        sends = [:]
        recordings = [:]
        shows = []
        episodes = []
        nextOffset = nil
        if let episode, scripts?.external?.id == Self.scriptID(episode.id) { scripts?.closeExternal() }
        episode = nil
        guest = nil
        guestPhoto = nil
        lastTakeChoices = [:]
        episodeScript = nil
        editWhenOpen = nil
        scriptWaiting = false
        sentVersions = [:]
        forgetTakes()
        forgetFinishingPreset()
        listMessage = nil
        episodeMessage = nil
    }

    // MARK: Shows and episodes

    func loadShows() {
        guard let api, isSignedIn else { return }
        loadingList = true
        listMessage = nil
        Task { @MainActor [weak self] in
            do {
                let shows = try await api.shows()
                guard let self else { return }
                self.shows = shows
                if showID == nil || !shows.contains(where: { $0.id == self.showID }) {
                    showID = shows.first?.id
                } else {
                    loadEpisodes()
                }
                if shows.isEmpty {
                    loadingList = false
                    listMessage = "No shows yet. Choose which shows StageView can use when you sign in."
                }
            } catch {
                self?.loadingList = false
                self?.listMessage = error.localizedDescription
            }
        }
    }

    static let pageSize = 50

    /// The first page of the show's episodes (newest first), for the current search.
    func loadEpisodes() {
        guard isSignedIn, showID != nil else {
            episodes = []
            nextOffset = nil
            return
        }
        episodes = []
        nextOffset = nil
        loadPage(offset: 0)
    }

    /// The next page, when the list scrolls to its end.
    func loadMoreEpisodes() {
        guard let nextOffset, !loadingList else { return }
        loadPage(offset: nextOffset)
    }

    private func loadPage(offset: Int) {
        guard let api, isSignedIn, let showID else { return }
        loadingList = true
        listMessage = nil
        let query = search.trimmingCharacters(in: .whitespaces)
        Task { @MainActor [weak self] in
            do {
                let page = try await api.episodes(show: showID, query: query, limit: Self.pageSize, offset: offset)
                guard let self, self.showID == showID,
                      query == search.trimmingCharacters(in: .whitespaces) else { return }
                let known = Set(episodes.map(\.id))
                episodes = (offset == 0 ? [] : episodes) + page.episodes.filter { offset == 0 || !known.contains($0.id) }
                nextOffset = page.nextOffset
                loadingList = false
                if episodes.isEmpty { listMessage = query.isEmpty ? "No episodes in this show yet." : "No episodes match." }
            } catch {
                self?.loadingList = false
                self?.listMessage = error.localizedDescription
            }
        }
    }

    static func scriptID(_ episodeID: String) -> String { "podglue:episode:\(episodeID)" }

    /// The PodGlue episode whose script is in the prompter, if any.
    var openEpisodeID: String? {
        guard let episode, scripts?.external?.id == Self.scriptID(episode.id) else { return nil }
        return episode.id
    }

    /// Loads an episode's script into the prompter and its guest into the lower third. The task
    /// is returned so an agent can wait for it (the window doesn't need to).
    @discardableResult
    func open(_ summary: PodGlueEpisodeSummary) -> Task<Void, Never>? {
        guard let api, isSignedIn else { return nil }
        loadingEpisodeID = summary.id
        episodeMessage = nil
        return Task { @MainActor [weak self] in
            do {
                async let episodeReply = api.episode(summary.id)
                async let scriptReply = api.script(episode: summary.id)
                let (episode, script) = try await (episodeReply, scriptReply)
                guard let self, loadingEpisodeID == summary.id else { return }
                self.episode = episode
                episodeScript = script
                scriptWaiting = false
                guest = nil
                guestPhoto = nil
                showsAllNotes = false
                loadTakes()
                let external = ScriptLibrary.ExternalScript(id: Self.scriptID(episode.id), title: episode.title)
                if let script {
                    scripts?.open(external: external, script: PodGlueScriptMapper.prompterScript(for: script, title: episode.title))
                } else {
                    // Still open it, so recordings are named after it and can be sent to it.
                    scripts?.open(external: external, script: PrompterScript(markdown: "# \(episode.title)", fallbackTitle: episode.title))
                    episodeMessage = "This episode doesn't have a script yet. Recordings still go to it."
                }
                loadingEpisodeID = nil
                if editWhenOpen == episode.id { editScript() }
                editWhenOpen = nil
                if let guestID = episode.guestId {
                    let card = try? await api.guest(guestID)
                    guard self.episode?.id == episode.id, let card else { return }
                    guest = card
                    prefillLowerThird(from: card)
                    loadPhoto(of: card)
                }
            } catch {
                guard let self, loadingEpisodeID == summary.id else { return }
                loadingEpisodeID = nil
                episodeMessage = error.localizedDescription
            }
        }
    }

    /// The guest's photo, over https only. It's a nicety: without it the card has a plain icon.
    private func loadPhoto(of guest: PodGlueGuestCard) {
        guard let url = guest.avatarUrl.flatMap(URL.init(string:)), url.scheme == "https" else { return }
        let session = self.session
        Task { @MainActor [weak self] in
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200, data.count < 10_000_000,
                  let self, self.guest?.id == guest.id else { return }
            guestPhoto = NSImage(data: data)
        }
    }

    private func prefillLowerThird(from guest: PodGlueGuestCard) {
        guard let lowerThird else { return }
        let current = lowerThird.get()
        let next = LowerThirdPrefill.apply(current: current, previouslyFilled: lastPrefill, guest: guest)
        lastPrefill = LowerThirdPrefill.apply(current: .init(title: "", subtitle: ""), previouslyFilled: nil, guest: guest)
        if next != current { lowerThird.set(next) }
    }

    // MARK: For AI agents

    /// The account's shows, episodes and one episode, fetched for an agent without changing
    /// what the Scripts tab shows.
    func fetchShows() async throws -> [PodGlueShow] {
        guard let api, isSignedIn else { throw PodGlueError.notSignedIn }
        return try await api.shows()
    }

    func fetchEpisodes(show: String, stage: String?, query: String?) async throws -> [PodGlueEpisodeSummary] {
        guard let api, isSignedIn else { throw PodGlueError.notSignedIn }
        return try await api.episodes(show: show, stage: stage, query: query, limit: Self.pageSize).episodes
    }

    func fetchEpisode(_ id: String) async throws -> PodGlueEpisode {
        guard let api, isSignedIn else { throw PodGlueError.notSignedIn }
        return try await api.episode(id)
    }

    // MARK: Recording

    /// Remembers which episode a recording belongs to (no network: the stage moves once a take is attached).
    func recordingStarted() {
        guard isSignedIn, let id = openEpisodeID, let episode else {
            recordingEpisode = nil
            return
        }
        recordingEpisode = (id, episode.title)
    }

    func recordingFinished(file: URL?, duration: TimeInterval) {
        showWaitingScript()
        defer { recordingEpisode = nil }
        guard let file, let target = recordingEpisode else { return }
        recordings[file] = Recording(file: file, duration: duration, episodeID: target.id, episodeTitle: target.title)
    }

    /// Continue This Take joined a new part onto `file`: it's now longer, and can be sent
    /// (again) as the whole take.
    func takeContinued(file: URL, duration: TimeInterval) {
        showWaitingScript()
        recordingEpisode = nil
        if let recording = recordings[file] {
            recordings[file] = Recording(file: file, duration: duration, episodeID: recording.episodeID,
                                         episodeTitle: recording.episodeTitle)
        }
        if case .sending = sends[file] { return }
        sends[file] = nil
        stopWatching(file)
        sentTakes[file] = nil
    }

    /// "Last take: move to Post-Prod" for one recording: what was ticked, or the setting.
    func isLastTake(_ file: URL) -> Bool { lastTakeChoices[file] ?? lastTakeMovesStage }
    func setLastTake(_ file: URL, _ on: Bool) { lastTakeChoices[file] = on }

    /// Whether `file` is being uploaded right now (it mustn't change underneath the upload).
    func isSending(_ file: URL) -> Bool {
        if case .sending = sends[file] { return true }
        return false
    }

    /// The episode a just-saved recording can be sent to.
    func recording(for file: URL) -> Recording? { isSignedIn ? recordings[file] : nil }

    /// Uploads the recording, attaches it to its episode as a take, and moves the episode on.
    /// Sending again after a failure carries on where it stopped.
    func send(_ file: URL) {
        guard isSignedIn else { return }
        if case .sending = sends[file] { return }
        if let job = uploadStore.load().first(where: { $0.file == file }) {
            run(job)
            return
        }
        guard let recording = recordings[file] else { return }
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        var job = PodGlueUploadJob(file: file, episodeID: recording.episodeID, episodeTitle: recording.episodeTitle,
                                   size: size, durationSeconds: Int(recording.duration.rounded()))
        if isLastTake(file) { job.moveToPostProd = true }
        uploadStore.save(job)
        run(job)
    }

    func retry(_ job: PodGlueUploadJob) { run(job) }

    func cancel(_ job: PodGlueUploadJob) {
        tasks[job.id]?.cancel()
        tasks[job.id] = nil
        uploadStore.remove(job.id)
        jobs.removeAll { $0.id == job.id }
        sends[job.file] = nil
    }

    private func resumeUnfinishedSends() {
        for job in uploadStore.load() where tasks[job.id] == nil { run(job) }
    }

    func run(_ job: PodGlueUploadJob) {
        guard let uploader, tasks[job.id] == nil else { return }
        let job = Self.current(job)
        let file = job.file
        sends[file] = .sending(job.fraction)
        upsert(job)
        let store = uploadStore
        tasks[job.id] = Task { @MainActor [weak self] in
            do {
                // After sign out (cancelled), nothing more is written for this account.
                let done = try await uploader.send(job, save: { if !Task.isCancelled { store.save($0) } }, progress: { fraction in
                    Task { @MainActor in
                        guard let self, case .sending = self.sends[file] else { return }
                        self.sends[file] = .sending(fraction)
                    }
                })
                store.remove(done.id)
                guard let self else { return }
                tasks[job.id] = nil
                sends[file] = .sent(stage: done.stage, message: done.sentMessage)
                upsert(done)
                if done.finished == true {
                    // A finished cut is only ever listed: nothing to follow, but the list has it now.
                    sentVersions[file] = done.fileModified
                    if episode?.id == done.episodeID { loadTakes() }
                }
                if let stage = done.stage, let episode, episode.id == done.episodeID {
                    self.episode?.stage = stage
                }
                if done.finished != true { sent(done) }
            } catch is CancellationError {
                self?.tasks[job.id] = nil
            } catch {
                guard let self else { return }
                tasks[job.id] = nil
                if Task.isCancelled { return }
                sends[file] = .failed(error.localizedDescription)
                if let saved = store.load().first(where: { $0.id == job.id }) { upsert(saved) }
                // A recording that's gone can't be sent: stop keeping it.
                if (error as? PodGlueUploader.Failure) == .fileMissing { store.remove(job.id) }
            }
        }
    }

    private func upsert(_ job: PodGlueUploadJob) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job } else { jobs.append(job) }
    }
}
