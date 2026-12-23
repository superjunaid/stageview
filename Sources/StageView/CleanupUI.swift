import AVFoundation
import AVKit
import SwiftUI

/// One take open in Clean Up: its plan while it's made and looked over, and the preview player.
final class CleanupReview: ObservableObject, Identifiable {
    enum State: Equatable {
        case working(String)
        case ready
        case failed(String)
    }

    /// Which cut is playing, and whether with the cut made.
    struct Playing: Equatable {
        let cut: Int
        let cleaned: Bool
    }

    let id = UUID()
    let takeID: ScriptLibrary.Take.ID
    let scriptID: String
    let file: URL
    @Published var state: State
    @Published var plan: Cleanup.Plan?
    @Published private(set) var playing: Playing?
    let player = AVPlayer()
    private var endObserver: NSObjectProtocol?

    init(takeID: ScriptLibrary.Take.ID, scriptID: String, file: URL, plan: Cleanup.Plan?) {
        self.takeID = takeID
        self.scriptID = scriptID
        self.file = file
        self.plan = plan
        state = plan == nil ? .working("Transcribing first…") : .ready
    }

    func setApply(_ cutID: Int, _ on: Bool) {
        guard let index = plan?.cuts.firstIndex(where: { $0.id == cutID }) else { return }
        plan?.cuts[index].apply = on
    }

    /// Plays from about 2 s before the cut to 2 s after it: the original, or with the cut made
    /// (and the other ticked cuts), joined as Finishing will join it.
    func preview(_ cut: Cleanup.Cut, cleaned: Bool) {
        stop()
        guard let plan else { return }
        playing = Playing(cut: cut.id, cleaned: cleaned)
        let asset = AVURLAsset(url: file)
        Task { @MainActor [weak self] in
            guard let self, playing == Playing(cut: cut.id, cleaned: cleaned) else { return }
            let item: AVPlayerItem
            if cleaned {
                let cuts = plan.applied.filter { $0.id != cut.id } + [cut]
                let kept = Cleanup.keptSegments(cutting: cuts.map { $0.start...$0.end }, duration: plan.duration)
                let join = Cleanup.length(of: kept.filter { $0.upperBound <= cut.start + 0.001 })
                let range = max(0, join - 2)...min(Cleanup.length(of: kept), join + 2)
                guard let composition = try? await CleanupRender.composition(of: asset, kept: kept, range: range) else {
                    playing = nil
                    return
                }
                item = AVPlayerItem(asset: composition)
                player.replaceCurrentItem(with: item)
            } else {
                item = AVPlayerItem(asset: asset)
                item.forwardPlaybackEndTime = CleanupRender.time(min(plan.duration, cut.end + 2))
                player.replaceCurrentItem(with: item)
                await player.seek(to: CleanupRender.time(max(0, cut.start - 2)), toleranceBefore: .zero, toleranceAfter: .zero)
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

/// The take's words with timings, kept so Clean Up only listens to a take once
/// (Application Support/StageView/Transcripts). A take that changed since (Continue This Take)
/// is heard again.
enum CleanupTranscripts {
    private struct Stored: Codable {
        var size: Int
        var language: String?
        var words: [Cleanup.Word]
    }

    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView/Transcripts", isDirectory: true)
    }

    /// Whether the take's words were kept already.
    static func has(id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(id.uuidString).json").path)
    }

    static func words(for take: URL, id: UUID, language: String?) async throws -> [Cleanup.Word] {
        let size = (try? take.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let file = folder.appendingPathComponent("\(id.uuidString).json")
        if let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Stored.self, from: data),
           stored.size == size, stored.language == language {
            return stored.words
        }
        let words = try await Finishing.words(of: take, language: language)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Stored(size: size, language: language, words: words)).write(to: file, options: .atomic)
        return words
    }
}

/// Shows Clean Up when a take is opened in it (from the take list or the Recording saved bar).
struct CleanupSheetHost: ViewModifier {
    @EnvironmentObject var scripts: ScriptLibrary

    func body(content: Content) -> some View {
        content.sheet(item: $scripts.review) { review in
            CleanupSheet(review: review).environmentObject(scripts)
        }
    }
}

/// The cuts Clean Up proposes for a take: tick or untick each, play it before and after, then
/// finish with the ones ticked.
struct CleanupSheet: View {
    @EnvironmentObject var scripts: ScriptLibrary
    @ObservedObject var review: CleanupReview

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Clean Up").font(.headline)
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
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                if let plan = review.plan { content(plan) }
            }
            HStack {
                Text("The original take is kept.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { scripts.closeCleanup() }
                    .keyboardShortcut(.cancelAction)
                Button("Finish with these cuts") { scripts.finishWithCuts(review) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(review.state != .ready || review.plan == nil)
            }
        }
        .padding(18)
        .frame(width: 600, height: 580)
        .onDisappear { review.stop() }
    }

    @ViewBuilder
    private func content(_ plan: Cleanup.Plan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(plan.summary).bold()
            if plan.automatic && !plan.reviewed {
                Text("These cuts were made when you starred the take. Untick any you want back, then finish again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let note = plan.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        if plan.cuts.isEmpty {
            Spacer()
        } else {
            VideoPlayer(player: review.player)
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .background(Color.black)
            List {
                ForEach(plan.cuts) { cut in
                    row(cut)
                }
            }
            .listStyle(.inset)
        }
    }

    private func row(_ cut: Cleanup.Cut) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("Make this cut", isOn: Binding(get: { cut.apply }, set: { review.setApply(cut.id, $0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help(cut.apply ? "This cut is made. Untick to keep this part." : "Kept. Tick to cut it.")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(cut.kind.title).bold()
                    Text("\(Cleanup.clock(cut.start)) · \(Cleanup.seconds(cut.duration))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(cut.reason).font(.caption).foregroundStyle(.secondary)
                if !cut.removed.isEmpty {
                    Text("\(Text(cut.before.isEmpty ? "" : "…\(cut.before) ").foregroundStyle(.secondary))\(Text(cut.removed).strikethrough(cut.apply).foregroundStyle(cut.apply ? Color.red : Color.primary))\(Text(cut.after.isEmpty ? "" : " \(cut.after)…").foregroundStyle(.secondary))")
                        .font(.callout)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            previewButton(cut, cleaned: false, title: "Before")
            previewButton(cut, cleaned: true, title: "After")
        }
        .padding(.vertical, 3)
        .opacity(cut.apply ? 1 : 0.7)
    }

    private func previewButton(_ cut: Cleanup.Cut, cleaned: Bool, title: String) -> some View {
        let playing = review.playing == CleanupReview.Playing(cut: cut.id, cleaned: cleaned)
        return Button {
            playing ? review.stop() : review.preview(cut, cleaned: cleaned)
        } label: {
            Label(title, systemImage: playing ? "stop.fill" : "play.fill")
        }
        .controlSize(.small)
        .help(cleaned ? "Play it with this cut made" : "Play the original around this cut")
    }
}

/// Used only on the main thread; the player's notifications arrive on the main queue.
extension CleanupReview: @unchecked Sendable {}
