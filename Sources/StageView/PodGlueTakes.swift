import AppKit
import SwiftUI

// An episode's takes in PodGlue: the list, choosing the episode's video, and how a take is
// getting on after Send.

extension PodGlueStudio {
    /// What an episode has as its video now.
    enum EpisodeVideo: Equatable {
        case none
        case take(String)
        /// A video that isn't one of its takes (uploaded in PodGlue, say).
        case other

        init(takes: [PodGlueTake], hasVideo: Bool?) {
            if let used = takes.first(where: { $0.inUse == true && $0.kind == "video" }) {
                self = .take(used.id)
            } else {
                self = hasVideo == true ? .other : .none
            }
        }
    }

    /// "Use as Episode Video" on an episode that already has a video: asked about first.
    struct VideoChoice: Identifiable, Equatable {
        let id = UUID()
        let episodeID: String
        let episodeTitle: String
        let takeID: String
        /// The video that would be replaced.
        let current: EpisodeVideo
        /// The episode's video changed after the person last said yes.
        var changed = false
        var hasTranscript = false

        /// What saying yes does, in full.
        var explanation: String {
            var parts: [String] = []
            if changed { parts.append("The episode's video changed in PodGlue while you were choosing.") }
            parts.append("\u{201C}\(episodeTitle)\u{201D} already has a video, and this take will replace it.")
            parts.append(current == .other ? "The current video isn't one of the episode's takes, so you can't switch back to it from here."
                         : "The current one stays in the episode's takes.")
            if hasTranscript { parts.append("The episode keeps the transcript it has, made from the current video.") }
            return parts.joined(separator: " ")
        }
    }

    /// How choosing a take went, shown by the take.
    struct VideoNote: Equatable {
        let takeID: String
        let text: String
    }

    /// A recording that's been sent, and where it got to in PodGlue.
    struct SentTake: Equatable {
        let episodeID: String
        let episodeTitle: String
        let takeID: String?
        /// Only listed: the episode's video is another one.
        var listedOnly: Bool
        /// `uploaded`, `transcribing`, `ready`, `failed`, `not_started`, or nil before PodGlue has said.
        var progress: String?
        var message: String
        /// How "Last take: move to Post-Prod" went.
        var stageNote: String?
        var appUrl: String?
    }

    // MARK: The list

    func forgetTakes() {
        watchers.values.forEach { $0.cancel() }
        watchers = [:]
        sentTakes = [:]
        takes = []
        loadingTakes = false
        takesMessage = nil
        videoChoice = nil
        choosingTakeID = nil
        videoNote = nil
    }

    /// The open episode's takes, newest first.
    @discardableResult
    func loadTakes() -> Task<Void, Never>? {
        guard let api, isSignedIn, let id = episode?.id else { return nil }
        if takesEpisodeID != id { takes = [] }
        takesEpisodeID = id
        loadingTakes = true
        takesMessage = nil
        return Task { @MainActor [weak self] in
            do {
                let takes = try await api.takes(episode: id)
                guard let self, episode?.id == id else { return }
                self.takes = takes
                loadingTakes = false
            } catch {
                guard let self, episode?.id == id else { return }
                loadingTakes = false
                takesMessage = error.localizedDescription
            }
        }
    }

    // MARK: The episode's video

    /// Makes a take the episode's video. An episode that already has one is asked about first.
    @discardableResult
    func useAsEpisodeVideo(take: String, episode id: String, title: String) -> Task<Void, Never>? {
        choose(take: take, episode: id, title: title, confirmed: nil)
    }

    /// The person said yes to replacing the video.
    @discardableResult
    func confirm(_ choice: VideoChoice) -> Task<Void, Never>? {
        videoChoice = nil
        return choose(take: choice.takeID, episode: choice.episodeID, title: choice.episodeTitle, confirmed: choice.current)
    }

    /// What the episode has is read fresh each time, so a video that arrived since the list was
    /// loaded, or since the question was asked, is never replaced without asking about it.
    private func choose(take: String, episode id: String, title: String, confirmed: EpisodeVideo?) -> Task<Void, Never>? {
        guard let api, isSignedIn, choosingTakeID == nil else { return nil }
        choosingTakeID = take
        videoNote = nil
        return Task { @MainActor [weak self] in
            defer { self?.choosingTakeID = nil }
            do {
                async let takesReply = api.takes(episode: id)
                async let episodeReply = api.episode(id)
                let (takes, episode) = try await (takesReply, episodeReply)
                guard let self, isSignedIn else { return }
                show(takes, for: id)
                if self.episode?.id == id { self.episode = episode }
                let current = EpisodeVideo(takes: takes, hasVideo: episode.hasVideo)
                if current == .take(take) {
                    videoNote = VideoNote(takeID: take, text: "This take is already the episode's video.")
                    chosen(take, episode: id)
                    return
                }
                if current != .none, current != confirmed {
                    videoChoice = VideoChoice(episodeID: id, episodeTitle: title, takeID: take, current: current,
                                              changed: confirmed != nil, hasTranscript: episode.transcription?.status == "ready")
                    return
                }
                let reply = try await api.chooseTake(episode: id, take: take)
                guard isSignedIn else { return }
                if self.episode?.id == id {
                    if let stage = reply.stage { self.episode?.stage = stage }
                    self.episode?.hasVideo = true
                }
                videoNote = VideoNote(takeID: take, text: Self.chosenMessage(reply))
                chosen(take, episode: id)
                if let fresh = try? await api.takes(episode: id) { show(fresh, for: id) }
            } catch {
                guard let self, isSignedIn else { return }
                if (error as? PodGlueError)?.code == "episode_changed" {
                    videoNote = VideoNote(takeID: take, text: "The episode's video changed in PodGlue while you were choosing, so nothing was replaced. The takes are up to date now; choose again.")
                    if let fresh = try? await api.takes(episode: id) { show(fresh, for: id) }
                } else {
                    videoNote = VideoNote(takeID: take, text: "Couldn't use this take: \(error.localizedDescription)")
                }
            }
        }
    }

    private func show(_ takes: [PodGlueTake], for id: String) {
        if episode?.id == id { self.takes = takes }
    }

    /// Sent recordings follow the change: this one is the episode's video, the others aren't.
    @MainActor
    private func chosen(_ take: String, episode id: String) {
        for (file, sent) in sentTakes where sent.episodeID == id && sent.takeID != nil {
            sentTakes[file]?.listedOnly = sent.takeID != take
            stopWatching(file)
            watch(file)
        }
    }

    static func chosenMessage(_ reply: PodGlueChosenTake) -> String {
        let done = "This take is the episode's video now."
        switch reply.transcription {
        case "queued": return done + " Its transcript is on the way."
        case "not_queued", "failed": return done + " " + notStarted(reply.transcriptionReason)
        default: return done
        }
    }

    // MARK: After Send

    /// A recording was sent: say so, and follow it while it's on screen.
    @MainActor
    func sent(_ job: PodGlueUploadJob) {
        let listed = job.outcome == "video_kept"
        sentTakes[job.file] = SentTake(episodeID: job.episodeID, episodeTitle: job.episodeTitle, takeID: job.takeID,
                                       listedOnly: listed,
                                       message: listed ? Self.listedMessage : job.sentMessage, stageNote: job.stageNote,
                                       appUrl: episode?.id == job.episodeID ? episode?.appUrl : nil)
        if episode?.id == job.episodeID {
            if job.outcome == "video_attached" { episode?.hasVideo = true }
            loadTakes()
        }
        watch(job.file)
    }

    static let listedMessage = "Sent. The episode already has a video, so this take is listed with its takes."

    static func notStarted(_ reason: String?) -> String {
        switch reason {
        case "not_owner": "The show owner can start the transcript in PodGlue."
        case "budget": "Transcript not started: out of transcription credit."
        case "skipped": "The transcript was skipped. You can start it in PodGlue."
        default: "The transcript hasn't started. You can start it in PodGlue."
        }
    }

    static func message(for status: PodGlueTakeStatus) -> String {
        switch status.progress {
        case "uploaded": listedMessage
        case "transcribing": "Sent. Transcribing in PodGlue…"
        case "ready": "Sent. The transcript is ready."
        case "failed":
            "Sent. The transcript didn't work" + (status.episode.transcription?.error.map { ": \($0)" } ?? ". You can start it again in PodGlue.")
        case "not_started": "Sent. " + notStarted(status.notStartedReason)
        default: "Sent."
        }
    }

    /// The recording came on screen, or left it: PodGlue is only asked about ones on screen.
    @MainActor
    func recordingAppeared(_ file: URL) {
        visibleRecordings.insert(file)
        watch(file)
    }

    @MainActor
    func recordingDisappeared(_ file: URL) {
        visibleRecordings.remove(file)
        stopWatching(file)
    }

    func stopWatching(_ file: URL) {
        watchers[file]?.cancel()
        watchers[file] = nil
    }

    /// Asks how a sent take is getting on, less and less often, until there's nothing more to wait
    /// for. Transcribing is the only state that moves by itself.
    @MainActor
    func watch(_ file: URL) {
        guard let api, isSignedIn, visibleRecordings.contains(file), watchers[file] == nil,
              let sent = sentTakes[file], let take = sent.takeID else { return }
        watchers[file] = Task { @MainActor [weak self] in
            var asked = 0, failures = 0
            while !Task.isCancelled, asked < 120 {
                if self?.recordingInProgress() != true {
                    do {
                        let status = try await api.takeStatus(episode: sent.episodeID, take: take)
                        guard !Task.isCancelled, let self else { return }
                        failures = 0
                        apply(status, to: file)
                        if status.progress != "transcribing" { break }
                    } catch {
                        failures += 1
                        // A dropped connection is worth another try; a refusal isn't.
                        let refused = (error as? PodGlueError).map { !PodGlueUploader.isRetryable($0) } ?? false
                        if refused || failures >= 5 { break }
                    }
                }
                asked += 1
                guard let delay = self?.watchDelay(asked) else { return }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            // Stopped from outside: someone else may be watching this file by now.
            if !Task.isCancelled { self?.watchers[file] = nil }
        }
    }

    private func apply(_ status: PodGlueTakeStatus, to file: URL) {
        guard var sent = sentTakes[file] else { return }
        sent.progress = status.progress
        sent.listedOnly = status.take.inUse != true
        sent.message = Self.message(for: status)
        sent.appUrl = status.episode.appUrl ?? sent.appUrl
        if sent != sentTakes[file] { sentTakes[file] = sent }
        if episode?.id == sent.episodeID, let stage = status.episode.stage, episode?.stage != stage { episode?.stage = stage }
    }

    /// Opens an episode's page in PodGlue (https links only).
    static func openInPodGlue(_ appUrl: String?) {
        if let url = link(appUrl) { NSWorkspace.shared.open(url) }
    }

    static func link(_ appUrl: String?) -> URL? {
        appUrl.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
    }
}

// MARK: - Views

/// Asks before a take replaces an episode's video.
struct EpisodeVideoQuestionHost: ViewModifier {
    @EnvironmentObject var podglue: PodGlueStudio

    func body(content: Content) -> some View {
        content.alert("Replace the episode's video?",
                      isPresented: Binding(get: { podglue.videoChoice != nil }, set: { if !$0 { podglue.videoChoice = nil } }),
                      presenting: podglue.videoChoice) { choice in
            Button("Replace Video", role: .destructive) { podglue.confirm(choice) }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(choice.explanation)
        }
    }
}

/// The open episode under the PodGlue list: its guest, stage and notes, and its takes in PodGlue.
struct PodGlueEpisodeCard: View {
    @EnvironmentObject var podglue: PodGlueStudio
    let episode: PodGlueEpisode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let guest = podglue.guest {
                    photo
                    VStack(alignment: .leading, spacing: 1) {
                        Text(guest.name).bold().lineLimit(1)
                        if let headline = guest.headline ?? guest.lowerThird?.subtitle {
                            Text(headline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .help("The lower third is filled from the guest, unless you typed your own")
                } else {
                    Text(episode.title).bold().lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(PodGlueStage.label(for: episode.stage))
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.18), in: Capsule())
                    .fixedSize()
                    .help("The episode's stage in PodGlue")
                EditPodGlueScriptButton()
                OpenInPodGlueButton(appUrl: episode.appUrl)
            }
            if let notes = episode.notes { notesView(notes) }
            takesView
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var photo: some View {
        if let image = podglue.guestPhoto {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                .frame(width: 34, height: 34)
                .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle").font(.system(size: 28)).foregroundStyle(.secondary)
        }
    }

    /// The first lines; click for the rest.
    private func notesView(_ notes: String) -> some View {
        Group {
            if podglue.showsAllNotes {
                ScrollView { Text(notes).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 110)
                Button("Show Less") { podglue.showsAllNotes = false }.buttonStyle(.link)
            } else {
                Button { podglue.showsAllNotes = true } label: {
                    Text(notes).lineLimit(2).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("The episode's notes. Click to read them all.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var takesView: some View {
        HStack(spacing: 6) {
            Text("Takes in PodGlue").font(.subheadline.bold())
            if !podglue.takes.isEmpty { Text("\(podglue.takes.count)").foregroundStyle(.secondary) }
            Spacer()
            if podglue.loadingTakes {
                ProgressView().controlSize(.mini)
            } else {
                Button { podglue.loadTakes() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Refresh the takes")
            }
        }
        if let message = podglue.takesMessage {
            Text(message).font(.caption).foregroundStyle(.orange)
        } else if podglue.takes.isEmpty {
            if !podglue.loadingTakes { Text("None yet.").font(.caption).foregroundStyle(.secondary) }
        } else if podglue.takes.count > 3 {
            ScrollView { rows }.frame(height: 118)
        } else {
            rows
        }
        if let note = podglue.videoNote, podglue.takes.contains(where: { $0.id == note.takeID }) {
            Text(note.text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var rows: some View {
        VStack(spacing: 6) {
            ForEach(podglue.takes) { take in
                // Side by side, or stacked when the library is narrow.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        words(take)
                        Spacer(minLength: 4)
                        use(take)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        words(take)
                        use(take)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func words(_ take: PodGlueTake) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(PodGlueTakeText.title(take)).lineLimit(1)
            Text(PodGlueTakeText.detail(take)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private func use(_ take: PodGlueTake) -> some View {
        if take.inUse == true {
            Label(take.kind == "video" ? "Episode video" : "Episode audio", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .fixedSize()
        } else if take.kind == "video" {
            UseAsEpisodeVideoButton(take: take.id, episode: episode.id, title: episode.title)
        }
    }
}

/// A take's words in the PodGlue list (pure, tested).
enum PodGlueTakeText {
    /// "Dec 1, 5:00 PM", with the year for an older one.
    static func title(_ take: PodGlueTake, now: Date = .now) -> String {
        guard let created = take.created else { return "Take" }
        let thisYear = Calendar.current.isDate(created, equalTo: now, toGranularity: .year)
        let style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        return thisYear ? created.formatted(style.hour().minute()) : created.formatted(style.year())
    }

    /// "12:04", "12:04 · Finished, vertical", "Audio".
    static func detail(_ take: PodGlueTake) -> String {
        var parts: [String] = []
        if let seconds = take.durationSeconds { parts.append(length(seconds)) }
        if take.finished == true { parts.append(take.variant.map { "Finished, \($0)" } ?? "Finished") }
        if take.kind == "audio" { parts.append("Audio") }
        return parts.isEmpty ? "Raw take" : parts.joined(separator: " · ")
    }

    static func length(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct UseAsEpisodeVideoButton: View {
    @EnvironmentObject var podglue: PodGlueStudio
    let take: String
    let episode: String
    let title: String

    var body: some View {
        if podglue.choosingTakeID == take {
            ProgressView().controlSize(.small)
        } else {
            Button("Use as Episode Video") { podglue.useAsEpisodeVideo(take: take, episode: episode, title: title) }
                .controlSize(.small)
                .fixedSize()
                .disabled(podglue.choosingTakeID != nil)
                .help("Make this take the video of \u{201C}\(title)\u{201D}. If the episode already has one, you're asked first.")
        }
    }
}

struct OpenInPodGlueButton: View {
    let appUrl: String?
    /// With its name, or the icon alone.
    var titled = false

    var body: some View {
        if PodGlueStudio.link(appUrl) != nil {
            Button { PodGlueStudio.openInPodGlue(appUrl) } label: {
                if titled {
                    Text("Open in PodGlue")
                } else {
                    Image(systemName: "arrow.up.forward.square")
                }
            }
            .help("Open in PodGlue: the episode's page in your browser")
            .modifier(BorderlessUnless(titled: titled))
        }
    }

    private struct BorderlessUnless: ViewModifier {
        let titled: Bool
        func body(content: Content) -> some View {
            if titled { content } else { content.buttonStyle(.borderless) }
        }
    }
}

/// PodGlue's own line in the Recording saved bar, for a recording made from an episode: Send, how
/// it's going, and what can be done with the take once it's there.
struct PodGlueSendRow: View {
    @EnvironmentObject var podglue: PodGlueStudio
    let file: URL

    var body: some View {
        if let recording = podglue.recording(for: file) {
            HStack(spacing: 10) {
                if let sent = podglue.sentTakes[file], case .sent = podglue.sends[file] {
                    sentLine(sent)
                } else {
                    Text("For \u{201C}\(recording.episodeTitle)\u{201D}")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if podglue.sends[file] == nil {
                        Toggle("Last take: move to Post-Prod",
                               isOn: Binding(get: { podglue.isLastTake(file) }, set: { podglue.setLastTake(file, $0) }))
                            .toggleStyle(.checkbox)
                            .fixedSize()
                            .help("After sending, moves the episode to Post-Prod. It never moves back from a later stage.")
                    }
                    SendToPodGlueControl(file: file)
                }
            }
            .onAppear { podglue.recordingAppeared(file) }
            .onDisappear { podglue.recordingDisappeared(file) }
        }
    }

    @ViewBuilder
    private func sentLine(_ sent: PodGlueStudio.SentTake) -> some View {
        if sent.progress == "transcribing" {
            ProgressView().controlSize(.small)
        } else {
            let trouble = sent.progress == "failed"
            Image(systemName: trouble ? "exclamationmark.icloud.fill" : "checkmark.icloud.fill")
                .foregroundStyle(trouble ? Color.orange : Color.green)
        }
        Text(text(sent))
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        if sent.listedOnly, let take = sent.takeID {
            UseAsEpisodeVideoButton(take: take, episode: sent.episodeID, title: sent.episodeTitle)
        }
        OpenInPodGlueButton(appUrl: sent.appUrl, titled: true)
            .controlSize(.small)
            .fixedSize()
    }

    private func text(_ sent: PodGlueStudio.SentTake) -> String {
        let note = podglue.videoNote.flatMap { $0.takeID == sent.takeID ? $0.text : nil }
        return [sent.message, sent.stageNote, note].compactMap { $0 }.joined(separator: " ")
    }
}
