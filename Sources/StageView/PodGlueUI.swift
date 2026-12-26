import SwiftUI

/// Settings → PodGlue: sign in, see the account, sign out, and sends in progress.
struct PodGlueSettings: View {
    @EnvironmentObject var podglue: PodGlueStudio

    var body: some View {
        Form {
            switch podglue.account {
            case .unavailable:
                Section {
                    Text("Connecting StageView to PodGlue is coming soon.")
                } footer: {
                    Text("You'll be able to read an episode's script on the prompter, fill the lower third from the guest, and send recordings straight to the episode.")
                        .foregroundStyle(.secondary)
                }
            case .signedOut, .signingIn:
                Section {
                    LabeledContent("Account", value: "Not signed in")
                    HStack {
                        Button("Sign in with PodGlue") { podglue.signIn() }
                            .disabled(podglue.account == .signingIn)
                        if podglue.account == .signingIn { ProgressView().controlSize(.small) }
                    }
                    if let message = podglue.accountMessage {
                        Text(message).foregroundStyle(.orange)
                    }
                } footer: {
                    Text("Opens PodGlue in a browser window. You choose which shows StageView can use.")
                        .foregroundStyle(.secondary)
                }
            case .signedIn(let email):
                Section {
                    LabeledContent("Account", value: email ?? "Signed in")
                    Button("Sign Out") { podglue.signOut() }
                } footer: {
                    Text("Scripts shows a PodGlue source next to your folder. Recordings made from an episode can be sent to it.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Last take: move to Post-Prod", isOn: $podglue.lastTakeMovesStage)
                } header: {
                    Text("Sending")
                } footer: {
                    Text("Ticks this for you at Send. You can change it for each take. An episode never moves back from a later stage.")
                        .foregroundStyle(.secondary)
                }
                if !podglue.jobs.isEmpty {
                    Section("Sending to PodGlue") {
                        ForEach(podglue.jobs) { job in
                            PodGlueJobRow(job: job)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct PodGlueJobRow: View {
    @EnvironmentObject var podglue: PodGlueStudio
    let job: PodGlueUploadJob

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(job.episodeTitle).lineLimit(1)
                Text(job.file.lastPathComponent).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            switch podglue.sends[job.file] {
            case .sending(let fraction):
                ProgressView(value: fraction).frame(width: 80)
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            case .sent(let stage, let message):
                Label(stage.map { "Sent, now \(PodGlueStage.label(for: $0))" } ?? "Sent", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .help(message)
            case .failed(let reason):
                Button("Try Again") { podglue.retry(job) }
                    .help(reason)
                Button("Stop") { podglue.cancel(job) }
            case nil:
                Button("Send") { podglue.retry(job) }
            }
        }
    }
}

/// Folder or PodGlue, above the Scripts list. Only there while signed in.
struct PodGlueSourcePicker: View {
    @EnvironmentObject var podglue: PodGlueStudio

    var body: some View {
        Picker("Scripts from", selection: $podglue.source) {
            Text("Folder").tag(PodGlueStudio.Source.folder)
            Text("PodGlue").tag(PodGlueStudio.Source.podglue)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

/// The PodGlue source in Scripts: pick a show, then an episode; its script goes on the prompter.
struct PodGlueEpisodesView: View {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var camera: CameraController

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if podglue.shows.isEmpty {
                    Text("PodGlue").foregroundStyle(.secondary)
                } else {
                    Picker("Show", selection: $podglue.showID) {
                        ForEach(podglue.shows) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                }
                Spacer()
                if podglue.loadingList { ProgressView().controlSize(.small) }
                Button { podglue.loadShows() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            TextField("Search episodes", text: $podglue.search)
                .textFieldStyle(.roundedBorder)
                .onSubmit { podglue.loadEpisodes() }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            Divider()

            List(selection: Binding(get: { podglue.openEpisodeID }, set: { id in
                if let id, let episode = podglue.episodes.first(where: { $0.id == id }) { podglue.open(episode) }
            })) {
                ForEach(podglue.episodes) { episode in
                    row(episode).tag(Optional(episode.id))
                        .onAppear {
                            // Newest first, 50 at a time: fetch more as the end comes into view.
                            if episode.id == podglue.episodes.last?.id { podglue.loadMoreEpisodes() }
                        }
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let episode = podglue.episodes.first(where: { $0.id == id }) {
                    Button("Edit Script…") { podglue.editScript(of: episode) }.disabled(camera.isRecording)
                }
            } primaryAction: { ids in
                // Double-click an episode to edit its script, as with a script in the folder.
                if let id = ids.first, let episode = podglue.episodes.first(where: { $0.id == id }) { podglue.editScript(of: episode) }
            }
            .overlay {
                if podglue.episodes.isEmpty, let message = podglue.listMessage {
                    ContentUnavailableView {
                        Label("No Episodes", systemImage: "list.bullet.rectangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { podglue.loadShows() }
                    }
                }
            }

            if let message = podglue.episodeMessage {
                Divider()
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            if let episode = podglue.episode, podglue.openEpisodeID != nil {
                Divider()
                PodGlueEpisodeCard(episode: episode)
            }
        }
        .onAppear { if podglue.shows.isEmpty { podglue.loadShows() } }
    }

    private func row(_ episode: PodGlueEpisodeSummary) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title).lineLimit(2)
                Text([episode.number, PodGlueStage.label(for: currentStage(episode))].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if podglue.loadingEpisodeID == episode.id { ProgressView().controlSize(.small) }
        }
        .padding(.vertical, 2)
    }

    /// The list's stage, or the newer one after a send.
    private func currentStage(_ episode: PodGlueEpisodeSummary) -> String {
        podglue.episode?.id == episode.id ? podglue.episode?.stage ?? episode.stage : episode.stage
    }
}

/// "Send to PodGlue" in the Recording saved bar, for a recording made from a PodGlue episode.
struct SendToPodGlueControl: View {
    @EnvironmentObject var podglue: PodGlueStudio
    let file: URL

    var body: some View {
        if let recording = podglue.recording(for: file) {
            switch podglue.sends[file] {
            case nil:
                Button { podglue.send(file) } label: { Label("Send to PodGlue", systemImage: "arrow.up.circle") }
                    .help("Upload this recording to \u{201C}\(recording.episodeTitle)\u{201D} as a take")
            case .sending(let fraction):
                HStack(spacing: 6) {
                    ProgressView(value: fraction).frame(width: 70)
                    Text("Sending \(Int(fraction * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                .help("Sending to \u{201C}\(recording.episodeTitle)\u{201D}. It carries on after a restart.")
            case .sent(_, let message):
                Label(message, systemImage: "checkmark.icloud.fill")
                    .foregroundStyle(.green)
                    .lineLimit(1)
            case .failed(let reason):
                Button { podglue.send(file) } label: {
                    Label("Try Again", systemImage: "exclamationmark.triangle.fill")
                }
                .tint(.orange)
                .help("Couldn't send: \(reason) Click to carry on.")
            }
        }
    }
}
