import AppKit
import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// One take open in the trailer sheet: the plan while it's made and looked over, what it was cut
/// from (to plan it again at the other length) and the preview player.
final class TrailerReview: ObservableObject, Identifiable {
    enum State: Equatable {
        case working(String)
        case ready
        /// Under about 25 s of whole sentences: nothing to offer.
        case tooShort
        case failed(String)
    }

    /// What the plan is cut from, kept so the other length can be planned without listening again.
    struct Source {
        let input: Trailer.Candidates
        let kept: [ClosedRange<Double>]
        let duration: Double
        let frames: Trailer.Frames?
    }

    static let wholeTrailer = -1

    let id = UUID()
    let takeID: ScriptLibrary.Take.ID
    let scriptID: String
    let file: URL
    @Published var state: State
    @Published var plan: Trailer.Plan?
    /// Asking the on-device model for a title.
    @Published var suggestingTitle = false
    /// Typed by hand: a title suggested later doesn't replace it.
    @Published var titleEdited = false
    @Published var source: Source?
    /// The bite playing (its index), or `wholeTrailer`.
    @Published private(set) var playing: Int?
    let player = AVPlayer()
    private var endObserver: NSObjectProtocol?

    init(takeID: ScriptLibrary.Take.ID, scriptID: String, file: URL, plan: Trailer.Plan?) {
        self.takeID = takeID
        self.scriptID = scriptID
        self.file = file
        self.plan = plan
        state = plan == nil ? .working("Listening to the take…") : .ready
    }

    func setTitle(_ title: String) {
        guard plan?.title != title else { return }
        plan?.title = title
        plan?.titleFromModel = false
        titleEdited = true
    }

    func setLength(_ length: Trailer.Length) {
        guard let plan, plan.length != length, let source else { return }
        stop()
        self.plan = Trailer.replan(plan, input: source.input, kept: source.kept, duration: source.duration, length: length,
                                   frames: source.frames)
    }

    func move(_ index: Int, by offset: Int) {
        stop()
        plan?.move(index, by: offset)
    }

    func remove(_ index: Int) {
        stop()
        plan?.remove(index)
    }

    func swap(_ index: Int) {
        stop()
        plan?.swap(index)
    }

    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose music to play quietly under the trailer"
        if panel.runModal() == .OK, let url = panel.url { plan?.music = url }
    }

    /// Plays one bite from the take, or the whole trailer joined (no captions or music yet).
    func play(_ index: Int) {
        stop()
        guard let plan else { return }
        playing = index
        let asset = AVURLAsset(url: file)
        Task { @MainActor [weak self] in
            guard let self, playing == index else { return }
            let item: AVPlayerItem
            if index == Self.wholeTrailer {
                guard let composition = try? await CleanupRender.composition(of: asset, kept: plan.bites.map { $0.start...$0.end }) else {
                    playing = nil
                    return
                }
                item = AVPlayerItem(asset: composition)
                player.replaceCurrentItem(with: item)
            } else {
                guard plan.bites.indices.contains(index) else { return }
                let bite = plan.bites[index]
                item = AVPlayerItem(asset: asset)
                item.forwardPlaybackEndTime = CleanupRender.time(bite.end)
                player.replaceCurrentItem(with: item)
                await player.seek(to: CleanupRender.time(bite.start), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                self?.playing = nil
            }
            player.play()
        }
    }

    func stop() {
        player.pause()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        playing = nil
    }
}

/// Used only on the main thread; the player's notifications arrive on the main queue.
extension TrailerReview: @unchecked Sendable {}

// MARK: - Making trailers

extension ScriptLibrary {
    /// A take can have a trailer once it's been transcribed (its .srt or .txt, or the words Clean
    /// Up kept), or once a trailer was planned for it.
    func hasTranscript(_ take: Take) -> Bool {
        let base = take.file.deletingPathExtension()
        return take.trailer != nil || CleanupTranscripts.has(id: take.id)
            || ["srt", "txt"].contains { FileManager.default.fileExists(atPath: base.appendingPathExtension($0).path) }
    }

    func trailerFiles(for scriptID: String) -> (landscape: URL, vertical: URL) {
        let name = Self.fileSafe(fileTitle(for: scriptID))
        return (Self.finishedFolder.appendingPathComponent("\(name) (Trailer).mp4"),
                Self.finishedFolder.appendingPathComponent("\(name) (Trailer, Vertical).mp4"))
    }

    /// Opens the trailer sheet on a take: the plan made before, or, the first time, listens to the
    /// take (once; the words are kept), leaves out what Clean Up cuts, and plans one.
    @MainActor
    func openTrailer(_ takeID: Take.ID, in scriptID: String) {
        guard let take = takeLog[scriptID]?.first(where: { $0.id == takeID }) else { return }
        let review = TrailerReview(takeID: takeID, scriptID: scriptID, file: take.file, plan: take.trailer)
        trailerReview = review
        let fallbackTitle = fileTitle(for: scriptID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard #available(macOS 26, *) else { throw CleanupFailure("Trailers need macOS 26 or later.") }
                if review.plan == nil { review.state = .working("Leaving out the mistakes…") }
                let cleanup = await cleanupForTrailer(take, in: scriptID)
                if review.plan == nil { review.state = .working("Finding the moments…") }
                let file = take.file, id = take.id, language = prompterScript(for: scriptID)?.languageCode
                let source = try await Task.detached(priority: .utility) { () -> TrailerReview.Source in
                    let words = try await CleanupTranscripts.words(for: file, id: id, language: language)
                    let asset = AVURLAsset(url: file)
                    let duration = try await asset.load(.duration).seconds
                    let frames = Trailer.Frames(samples: try await Finishing.readMono(asset), sampleRate: Finishing.sampleRate)
                    let kept = cleanup.map(\.kept) ?? [0...duration]
                    return TrailerReview.Source(input: Trailer.candidates(words: words, kept: kept, duration: duration),
                                                kept: kept, duration: duration, frames: frames)
                }.value
                review.source = source
                guard review.plan == nil else { return }
                switch Trailer.plan(source.input, kept: source.kept, duration: source.duration, length: .short,
                                    frames: source.frames, title: fallbackTitle) {
                case .tooShort:
                    review.state = .tooShort
                case .plan(let plan):
                    review.plan = plan
                    review.state = .ready
                    storeTrailer(plan, for: takeID, in: scriptID)
                    suggestTitle(review, fallback: fallbackTitle)
                }
            } catch {
                if review.plan == nil { review.state = .failed(error.localizedDescription) }
            }
        }
    }

    /// Asks the on-device model for a title in the background; the sheet works meanwhile.
    @MainActor
    private func suggestTitle(_ review: TrailerReview, fallback: String) {
        guard let bites = review.plan?.bites else { return }
        review.suggestingTitle = true
        Task { @MainActor [weak self] in
            let result = await TrailerTitle.make(for: bites, fallback: fallback, provider: TrailerTitle.onDevice)
            review.suggestingTitle = false
            guard !review.titleEdited, var plan = review.plan else { return }
            plan.title = result.title
            plan.titleFromModel = result.fromModel
            review.plan = plan
            self?.storeTrailer(plan, for: review.takeID, in: review.scriptID)
        }
    }

    @MainActor
    func closeTrailer() {
        trailerReview?.stop()
        trailerReview = nil
    }

    /// Why a trailer can't be made right now, or nil.
    var trailerBlocker: String? {
        camera?.isRecording == true || camera?.countdown != nil ? "Stop recording first: trailers are made when nothing is recording." : nil
    }

    /// Keeps the plan as it's set in the sheet and makes both files from it, in the background at
    /// low priority. Starting a recording stops it.
    @MainActor
    func makeTrailer(_ review: TrailerReview) {
        guard var plan = review.plan, trailerBlocker == nil,
              let take = takeLog[review.scriptID]?.first(where: { $0.id == review.takeID }) else { return }
        let takeID = review.takeID, scriptID = review.scriptID
        if plan.title.trimmingCharacters(in: .whitespaces).isEmpty { plan.title = fileTitle(for: scriptID) }
        storeTrailer(plan, for: takeID, in: scriptID)
        closeTrailer()
        let files = trailerFiles(for: scriptID)
        trailerMaking[takeID] = .working
        let file = take.file
        let work = Task.detached(priority: .background) {
            try await TrailerRender.render(take: file, plan: plan, landscape: files.landscape, vertical: files.vertical)
        }
        trailerTasks[takeID] = Task { @MainActor [weak self] in
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self else { return }
            trailerTasks[takeID] = nil
            switch result {
            case .success(let output):
                NSLog("StageView: trailer for %@: %.1f s, %.1f LUFS", file.lastPathComponent, output.duration, output.loudness)
                trailerMaking[takeID] = nil
                if var stored = takeLog[scriptID]?.first(where: { $0.id == takeID })?.trailer {
                    stored.made = [output.landscape, output.vertical]
                    storeTrailer(stored, for: takeID, in: scriptID)
                }
            case .failure(let error):
                if trailerMaking[takeID] == .working {
                    trailerMaking[takeID] = .failed(error is CancellationError ? "it was stopped" : error.localizedDescription)
                }
            }
        }
    }

    /// A recording started: trailers being made stop, so they never compete with it.
    func stopTrailers() {
        for (takeID, task) in trailerTasks {
            trailerMaking[takeID] = .failed("a recording started, so it stopped. Make it again when you're done")
            task.cancel()
        }
        trailerTasks = [:]
    }
}

// MARK: - Views

/// Shows the trailer sheet when a take is opened in it.
struct TrailerSheetHost: ViewModifier {
    @EnvironmentObject var scripts: ScriptLibrary

    func body(content: Content) -> some View {
        content.sheet(item: $scripts.trailerReview) { review in
            TrailerSheet(review: review).environmentObject(scripts)
        }
    }
}

/// Opens a take's trailer, or shows it being made.
struct TrailerButton: View {
    @EnvironmentObject var scripts: ScriptLibrary
    let take: ScriptLibrary.Take
    let scriptID: String

    var body: some View {
        switch scripts.trailerMaking[take.id] {
        case .working:
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("Trailer…").font(.caption).foregroundStyle(.secondary)
            }
            .help("Making the trailer (16:9 and vertical)")
        case .failed(let reason):
            Button { scripts.openTrailer(take.id, in: scriptID) } label: {
                Image(systemName: "film.stack").foregroundStyle(.orange)
            }
            .help("The trailer wasn't made: \(reason). Click to open it again.")
        case nil:
            let tooShort = take.duration < Trailer.minimumSpeech
            let transcribed = scripts.hasTranscript(take)
            Button { scripts.openTrailer(take.id, in: scriptID) } label: {
                Image(systemName: "film.stack")
                    .foregroundStyle(take.trailer?.made?.contains { FileManager.default.fileExists(atPath: $0.path) } == true ? Color.green : Color.primary)
            }
            .disabled(tooShort || !transcribed)
            .help(tooShort ? "Too short for a trailer"
                  : !transcribed ? "Trailer: the take needs a transcript first"
                  : take.trailer?.made != nil ? "Trailer: open it again to change it or make it again"
                  : "Trailer: pick the best moments for a 30 s trailer, check them, then make it")
        }
    }
}

/// The trailer's bites in order, to play, reorder, swap or remove, with the title, end card and
/// music, then Make Trailer for both shapes.
struct TrailerSheet: View {
    @EnvironmentObject var scripts: ScriptLibrary
    @ObservedObject var review: TrailerReview

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Trailer").font(.headline)
                Text(review.file.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            switch review.state {
            case .working(let message):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(message).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .tooShort:
                VStack(spacing: 6) {
                    Text("Too short for a trailer").bold()
                    Text("A trailer needs about 25 s of whole sentences, once the mistakes are left out.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                if let plan = review.plan { content(plan) }
            }
            footer
        }
        .padding(18)
        .frame(width: 640, height: 680)
        .onDisappear { review.stop() }
    }

    private var footer: some View {
        HStack {
            if let blocker = scripts.trailerBlocker, review.state == .ready {
                Text(blocker).font(.caption).foregroundStyle(.orange)
            } else {
                Text("The original take is kept.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(review.state == .ready ? "Cancel" : "Close") { scripts.closeTrailer() }
                .keyboardShortcut(.cancelAction)
            if review.state == .ready {
                Button("Make Trailer") { scripts.makeTrailer(review) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(review.plan?.bites.isEmpty != false || scripts.trailerBlocker != nil)
                    .help("Makes \u{201C}(Trailer)\u{201D} and \u{201C}(Trailer, Vertical)\u{201D} in Movies/StageView/Finished")
            }
        }
    }

    @ViewBuilder
    private func content(_ plan: Trailer.Plan) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TextField("Title", text: Binding(get: { review.plan?.title ?? "" }, set: { review.setTitle($0) }))
                .textFieldStyle(.roundedBorder)
            Picker("Length", selection: Binding(get: { plan.length }, set: { review.setLength($0) })) {
                ForEach(Trailer.Length.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(review.source == nil)
            .help("About 30 s or about 45 s. Changing it picks the moments again.")
        }
        Group {
            if review.suggestingTitle {
                Text("Suggesting a title on this Mac…")
            } else if plan.titleFromModel {
                Text("Title suggested on this Mac by Apple's model. Change it if you like.")
            } else {
                Text("The title is on the end card.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)

        VideoPlayer(player: review.player)
            .frame(height: 170)
            .frame(maxWidth: .infinity)
            .background(Color.black)

        HStack(spacing: 8) {
            let playingAll = review.playing == TrailerReview.wholeTrailer
            Button {
                playingAll ? review.stop() : review.play(TrailerReview.wholeTrailer)
            } label: {
                Label(playingAll ? "Stop" : "Play Trailer", systemImage: playingAll ? "stop.fill" : "play.fill")
            }
            .help("Play the bites joined, without captions or music")
            Text("\(plan.bites.count) bite\(plan.bites.count == 1 ? "" : "s"), \(Cleanup.seconds(plan.total)) plus the end card")
                .foregroundStyle(plan.withinLength ? Color.secondary : Color.orange)
                .monospacedDigit()
            Spacer()
        }
        ForEach(plan.warnings, id: \.self) { warning in
            Text(warning).font(.caption).foregroundStyle(.orange)
        }

        List {
            ForEach(Array(plan.bites.enumerated()), id: \.offset) { index, bite in
                row(plan, index, bite)
            }
        }
        .listStyle(.inset)

        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("End card").foregroundStyle(.secondary)
                TextField("A line under the title (optional), like \u{201C}Full video out now\u{201D}",
                          text: Binding(get: { review.plan?.endCardText ?? "" }, set: { review.plan?.endCardText = $0 }))
                    .textFieldStyle(.roundedBorder)
            }
            GridRow {
                Text("Music").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(plan.music?.lastPathComponent ?? "None")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") { review.chooseMusic() }
                        .help("A music file on this Mac, played quietly under the trailer and lower still under speech")
                    if plan.music != nil {
                        Button("None") { review.plan?.music = nil }
                    }
                }
            }
        }
    }

    private func row(_ plan: Trailer.Plan, _ index: Int, _ bite: Trailer.Bite) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(bite.role.title).bold()
                    Text("\(Cleanup.clock(bite.start)) · \(Cleanup.seconds(bite.duration))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(bite.text)
                    .font(.callout)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            let playing = review.playing == index
            Button { playing ? review.stop() : review.play(index) } label: {
                Image(systemName: playing ? "stop.fill" : "play.fill")
            }
            .help("Play this bite")
            Button { review.move(index, by: -1) } label: { Image(systemName: "arrow.up") }
                .disabled(!plan.canMove(index, by: -1))
                .help("Move up (the hook stays first, then the points, the payoff and the close)")
            Button { review.move(index, by: 1) } label: { Image(systemName: "arrow.down") }
                .disabled(!plan.canMove(index, by: 1))
                .help("Move down")
            Button { review.swap(index) } label: { Image(systemName: "shuffle") }
                .disabled(plan.nextAlternative(index) == nil)
                .help(plan.nextAlternative(index) == nil ? "No other moment for this \(bite.role.title.lowercased())"
                      : "Use another moment for this \(bite.role.title.lowercased())")
            Button { review.remove(index) } label: { Image(systemName: "trash") }
                .disabled(!plan.canRemove(index))
                .help(plan.canRemove(index) ? "Leave this bite out" : "A trailer needs its hook and at least one point")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.vertical, 3)
    }
}
