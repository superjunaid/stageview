import SwiftUI

/// The script as it scrolls on the prompter: read words dim, the next word is highlighted, and
/// the reading position stays on a marker a third of the way down. Sizes are relative to the
/// view, so the small monitor in the control window wraps the same way as the prompter.
struct PrompterScriptView: View {
    let script: PrompterScript
    let cursor: Int
    var textScale: Double = 1
    /// Space on each side of the text, as a share of the width.
    var margin: Double = 0.07
    /// The text size, when the container sets it (the floating window); otherwise from the height.
    var fixedFontSize: CGFloat?
    /// Where the reading position sits, from the top.
    var readingLine: CGFloat = Self.readingLine
    /// No black behind the text, with a dark outline so it reads over anything (floating window).
    var transparent = false
    /// Off only for offscreen snapshots.
    var scrolls = true

    static let readingLine: CGFloat = 0.33

    var body: some View {
        GeometryReader { geo in
            let fontSize = fixedFontSize ?? max(geo.size.height * 0.075 * textScale, 10)
            Group {
                if scrolls {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            lines(fontSize: fontSize, size: geo.size)
                        }
                        .onAppear { scroll(proxy, animated: false) }
                        .onChange(of: cursor) { scroll(proxy, animated: true) }
                        .onChange(of: script.title) { scroll(proxy, animated: false) }
                        .onChange(of: geo.size) { scroll(proxy, animated: false) }
                    }
                } else {
                    // Offscreen snapshots (ImageRenderer doesn't draw scroll views): from the top.
                    lines(fontSize: fontSize, size: geo.size)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                }
            }
            .overlay(alignment: script.rightToLeft ? .topTrailing : .topLeading) {
                // On the side the lines start from.
                marker(height: geo.size.height, fontSize: fontSize)
                    .offset(x: max(geo.size.width * margin - fontSize * 0.75, 0) * (script.rightToLeft ? -1 : 1))
            }
        }
        .background(transparent ? Color.clear : Color.black)
    }

    private func lines(fontSize: CGFloat, size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: fontSize * 0.35) {
            ForEach(script.lines) { line in
                WordFlow(spacing: fontSize * 0.28, lineSpacing: fontSize * 0.18, rightToLeft: line.rightToLeft) {
                    ForEach(Array(line.words.enumerated()), id: \.offset) { _, word in
                        wordView(word, cue: line.cue, size: fontSize)
                    }
                }
                .padding(.top, line.startsParagraph ? fontSize * 0.5 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, size.width * margin)
        .padding(.top, size.height * readingLine)
        .padding(.bottom, size.height * (1 - readingLine))
        .modifier(TextOutline(enabled: transparent, size: fontSize))
    }

    @ViewBuilder
    private func wordView(_ word: PrompterScript.Word, cue: Bool, size: CGFloat) -> some View {
        let text = Text(attributed(word.runs))
            .font(.system(size: cue ? size * 0.6 : size, weight: cue ? .semibold : .medium))
        if cue {
            text.foregroundStyle(Color.cyan.opacity(0.75)).italic()
        } else if let index = word.spokenIndex {
            text
                .foregroundStyle(index < cursor ? Color.white.opacity(0.35) : index == cursor ? Color.yellow : Color.white)
                .id("w\(index)")
        }
    }

    private func attributed(_ runs: [PrompterScript.Run]) -> AttributedString {
        runs.reduce(into: AttributedString()) { result, run in
            var piece = AttributedString(run.text)
            var intent: InlinePresentationIntent = []
            if run.bold { intent.insert(.stronglyEmphasized) }
            if run.italic { intent.insert(.emphasized) }
            if !intent.isEmpty { piece.inlinePresentationIntent = intent }
            result += piece
        }
    }

    /// The "needle": an arrow at the reading line.
    private func marker(height: CGFloat, fontSize: CGFloat) -> some View {
        Image(systemName: script.rightToLeft ? "arrowtriangle.left.fill" : "arrowtriangle.right.fill")
            .font(.system(size: fontSize * 0.5))
            .foregroundStyle(Color.yellow.opacity(0.8))
            .padding(script.rightToLeft ? .trailing : .leading, fontSize * 0.25)
            .shadow(color: transparent ? .black.opacity(0.8) : .clear, radius: 1.5)
            .offset(y: height * readingLine + fontSize * 0.2)
    }

    private func scroll(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !script.spoken.isEmpty else { return }
        let target = "w\(min(cursor, script.spoken.count - 1))"
        let anchor = UnitPoint(x: 0, y: readingLine)
        if animated {
            withAnimation(.easeInOut(duration: 0.45)) { proxy.scrollTo(target, anchor: anchor) }
        } else {
            proxy.scrollTo(target, anchor: anchor)
        }
    }
}

/// A thin dark edge around light text, so it stays readable over any background. Drawn once
/// for the whole block (not per word) to keep scrolling smooth.
struct TextOutline: ViewModifier {
    let enabled: Bool
    let size: CGFloat

    func body(content: Content) -> some View {
        if enabled {
            content
                .compositingGroup()
                .shadow(color: .black.opacity(0.95), radius: max(size * 0.03, 1))
                .shadow(color: .black.opacity(0.6), radius: max(size * 0.09, 2))
        } else {
            content
        }
    }
}

/// Lays words out in reading order, wrapping like text, so each word can be scrolled to.
/// Right-to-left lines (Arabic) start at the right edge and run leftwards.
struct WordFlow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    var rightToLeft = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews: subviews) {
            for (index, x) in row.items {
                // Words on a row share a baseline-ish bottom edge.
                let size = subviews[index].sizeThatFits(.unspecified)
                let left = rightToLeft ? bounds.maxX - x - size.width : bounds.minX + x
                subviews[index].place(at: CGPoint(x: left, y: bounds.minY + row.y + row.height - size.height),
                                      proposal: ProposedViewSize(size))
            }
        }
    }

    private struct Row {
        var items: [(Int, CGFloat)] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            var row = rows[rows.count - 1]
            let x = row.items.isEmpty ? 0 : row.width + spacing
            if !row.items.isEmpty && x + size.width > width {
                let next = Row(items: [(index, 0)], y: row.y + row.height + lineSpacing, width: size.width, height: size.height)
                rows.append(next)
                continue
            }
            row.items.append((index, x))
            row.width = x + size.width
            row.height = max(row.height, size.height)
            rows[rows.count - 1] = row
        }
        return rows.filter { !$0.items.isEmpty }
    }
}

// MARK: - Control window pieces

/// The Scripts tab of the library.
struct ScriptsPanel: View {
    @EnvironmentObject var scripts: ScriptLibrary
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var show: ShowController
    @Environment(\.openSettings) private var openSettings

    private var groups: [(folder: String, entries: [ScriptLibrary.Entry])] {
        Dictionary(grouping: scripts.entries, by: \.folder)
            .map { ($0.key, $0.value) }
            .sorted { $0.folder.localizedStandardCompare($1.folder) == .orderedAscending }
    }

    var body: some View {
        // Signed out (or PodGlue not set up), the Scripts tab is just the folder, as it always was.
        if podglue.isSignedIn {
            VStack(spacing: 0) {
                PodGlueSourcePicker()
                Divider()
                if podglue.usingPodGlue {
                    PodGlueEpisodesView()
                    if let id = scripts.external?.id, !scripts.takes(for: id).isEmpty {
                        Divider()
                        TakeList(scriptID: id)
                    }
                } else {
                    folderLibrary
                }
            }
        } else {
            folderLibrary
        }
    }

    private var folderLibrary: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(scripts.folder?.lastPathComponent ?? "No folder").lineLimit(1).truncationMode(.middle)
                Text("\(scripts.entries.count)").foregroundStyle(.secondary)
                Spacer()
                Button { scripts.newScript() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("Write a new script")
                Menu {
                    Button("New Script…") { scripts.newScript() }
                    Divider()
                    Button("Choose Folder…") { chooseFolder() }
                    Button("Refresh") { scripts.reload() }.disabled(scripts.folder == nil)
                    Button("Show Folder in Finder") {
                        if let folder = scripts.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    }
                    .disabled(scripts.folder == nil)
                    Button("Show Finished Videos") {
                        try? FileManager.default.createDirectory(at: ScriptLibrary.finishedFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(ScriptLibrary.finishedFolder)
                    }
                    Divider()
                    Button("Finish All Best Takes…") { scripts.startBatch() }
                        .disabled(scripts.unfinishedBestTakes.isEmpty)
                    Button("Finishing Settings…") {
                        show.route(.finishing)
                        openSettings()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            if scripts.batch != nil {
                BatchBanner()
                Divider()
            }

            List(selection: $scripts.selectedID) {
                ForEach(groups, id: \.folder) { group in
                    Section(group.folder.isEmpty ? "" : group.folder) {
                        ForEach(group.entries) { entry in
                            row(entry).tag(entry.id)
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let entry = scripts.entries.first(where: { $0.id == id }) {
                    Button("Edit…") { scripts.edit(entry) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
                    Divider()
                    Button("Move to Trash…") { scripts.confirmDelete(entry) }
                    if scripts.takes(for: entry) > 0 {
                        Button("Mark as Not Recorded") { scripts.clearTakes(for: entry) }
                    }
                }
            } primaryAction: { ids in
                // Double-click a script to edit it.
                if let id = ids.first, let entry = scripts.entries.first(where: { $0.id == id }) { scripts.edit(entry) }
            }
            .onDeleteCommand {
                if let entry = scripts.selected { scripts.confirmDelete(entry) }
            }
            .overlay {
                if scripts.folder == nil {
                    ContentUnavailableView {
                        Label("No Scripts", systemImage: "text.alignleft")
                    } description: {
                        Text("Write a script here, or choose a folder of scripts (.md or .txt). Subfolders are included.")
                    } actions: {
                        Button("New Script…") { scripts.newScript() }
                        Button("Choose Folder…") { chooseFolder() }
                    }
                } else if scripts.entries.isEmpty {
                    ContentUnavailableView {
                        Label("No scripts yet", systemImage: "doc.text")
                    } description: {
                        Text("Write one here, or add .md or .txt files to the folder.")
                    } actions: {
                        Button("New Script…") { scripts.newScript() }
                    }
                }
            }
            .sheet(item: $scripts.draft) { draft in
                ScriptEditorSheet(draft: draft).environmentObject(scripts)
            }

            if let id = scripts.selectedID, !scripts.takes(for: id).isEmpty {
                Divider()
                TakeList(scriptID: id)
            }
        }
    }

    private func row(_ entry: ScriptLibrary.Entry) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).lineLimit(2)
                Text("\(entry.minutes) min · \(entry.words) words")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            let takes = scripts.takes(for: entry)
            if scripts.bestTake(for: entry.id) != nil {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .help("Best take chosen (\(takes) take\(takes == 1 ? "" : "s"))")
            } else if takes > 0 {
                Label(takes > 1 ? "\(takes)" : "", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.bold())
                    .foregroundStyle(.green)
                    .help(takes == 1 ? "Recorded" : "Recorded \(takes) times")
            }
        }
        .padding(.vertical, 2)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use Folder"
        panel.message = "Choose the folder with your scripts"
        if panel.runModal() == .OK, let url = panel.url { scripts.choose(url) }
    }
}

/// The prompter controls in the control deck, shown while a script is open.
struct ScriptDeckRow: View {
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        HStack(spacing: 10) {
            Label("Script", systemImage: "text.alignleft")
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(width: 70, alignment: .leading)

            Button { scripts.step(-1) } label: { Image(systemName: "chevron.left") }
                .help("Previous script")
            Text(scripts.selected?.title ?? scripts.script?.title ?? "")
                .bold()
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 200, alignment: .leading)
            Button { scripts.step(1) } label: { Image(systemName: "chevron.right") }
                .help("Next script")

            Divider().frame(height: 18)

            Picker("Follow", selection: $scripts.mode) {
                Text("Voice").tag(ScriptLibrary.FollowMode.voice)
                Text("Timed").tag(ScriptLibrary.FollowMode.timed)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Voice: the prompter follows as you read. Timed: it scrolls at a steady pace.")

            if scripts.mode == .timed {
                Slider(value: $scripts.speed, in: 0.5...2).frame(width: 80)
                Text(String(format: "%.1f×", scripts.speed)).monospacedDigit().foregroundStyle(.secondary)
            }

            Button { scripts.toggle() } label: {
                Label(scripts.running ? "Pause" : "Rehearse", systemImage: scripts.running ? "pause.fill" : "play.fill")
            }
            .help("Run the prompter without recording (P). Recording starts it automatically.")
            Button { scripts.restart() } label: { Image(systemName: "arrow.counterclockwise") }
                .help("Back to the top")

            Spacer(minLength: 8)

            Group {
                if scripts.lost {
                    Label("Not hearing the script", systemImage: "ear.trianglebadge.exclamationmark")
                        .foregroundStyle(.orange)
                } else if let message = scripts.listenerMessage {
                    Text(message).foregroundStyle(.orange)
                } else if let script = scripts.script {
                    Text("\(script.minutes(from: scripts.cursor)) min left").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .lineLimit(1)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// The takes recorded from one script, newest first: star the best one, play or find any.
private struct TakeList: View {
    @EnvironmentObject var scripts: ScriptLibrary
    let scriptID: String

    var body: some View {
        let takes = scripts.takes(for: scriptID)
        VStack(alignment: .leading, spacing: 6) {
            Text("Takes").font(.headline)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(takes.enumerated().reversed()), id: \.element.id) { number, take in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Button { scripts.toggleBest(take.id, in: scriptID) } label: {
                                    Image(systemName: take.best ? "star.fill" : "star")
                                        .foregroundStyle(take.best ? Color.yellow : Color.secondary)
                                }
                                .help(take.best ? "Best take. Click to unmark." : "Mark as the best take")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Take \(number + 1)").fontWeight(take.best ? .bold : .regular)
                                    Text("\(Self.length(take.duration)) · \(take.recorded.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    CleanupNote(take: take, scriptID: scriptID)
                                }
                                Spacer()
                                if scripts.canCleanUp(scriptID) {
                                    CleanupButton(take: take, scriptID: scriptID, titled: false)
                                }
                                FinishControl(take: take, scriptID: scriptID)
                                TrailerButton(take: take, scriptID: scriptID)
                                Button { NSWorkspace.shared.open(take.file) } label: { Image(systemName: "play.circle") }
                                    .help("Play the original take")
                                Button { NSWorkspace.shared.activateFileViewerSelecting([take.file]) } label: {
                                    Image(systemName: "folder")
                                }
                                .help("Show in Finder")
                            }
                            .buttonStyle(.borderless)
                            // The full width, lined up with the take's name.
                            SendFinishedNote(take: take, scriptID: scriptID).padding(.leading, 26)
                        }
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .padding(12)
    }

    private static func length(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Finish a take, see it working, or open the finished file.
struct FinishControl: View {
    @EnvironmentObject var scripts: ScriptLibrary
    let take: ScriptLibrary.Take
    let scriptID: String

    var body: some View {
        switch scripts.finishing[take.id] {
        case .working:
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("Finishing…").font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let reason):
            Button { scripts.finish(take.id, in: scriptID) } label: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .help("Couldn't finish: \(reason). Click to try again.")
        case nil:
            if scripts.cleaningUp.contains(take.id) {
                // Starred with Finish automatically on: looking for mistakes before finishing.
                EmptyView()
            } else if let finished = take.finished, FileManager.default.fileExists(atPath: finished.path) {
                if let vertical = take.finishedVertical, FileManager.default.fileExists(atPath: vertical.path) {
                    Button { NSWorkspace.shared.open(vertical) } label: {
                        Image(systemName: "rectangle.portrait.fill").foregroundStyle(.green)
                    }
                    .help("Open the vertical (9:16) version")
                }
                Button { NSWorkspace.shared.open(finished) } label: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                }
                .help("Open the finished video")
            } else {
                Button { scripts.finish(take.id, in: scriptID) } label: { Image(systemName: "wand.and.stars") }
                    .help(Self.finishHelp(take.cleanup))
            }
        }
    }

    /// Says when Finish will use the cuts looked over in Clean Up.
    static func finishHelp(_ plan: Cleanup.Plan?) -> String {
        let base = "Finish: trim the dead air, set the loudness, make captions"
        guard let plan, plan.reviewed else { return base }
        let cuts = plan.applied.count
        return cuts == 0 ? base + " (no cuts chosen in Clean Up)"
            : base + ", with the \(cuts) cut\(cuts == 1 ? "" : "s") you chose in Clean Up"
    }
}

/// Opens Clean Up on a take, or shows it listening to the take.
struct CleanupButton: View {
    @EnvironmentObject var scripts: ScriptLibrary
    let take: ScriptLibrary.Take
    let scriptID: String
    /// With its name (the Recording saved bar), or the icon alone (the take list).
    let titled: Bool

    var body: some View {
        if scripts.finishing[take.id] == .working {
            EmptyView()
        } else if scripts.cleaningUp.contains(take.id) {
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("Cleaning up…").font(.caption).foregroundStyle(.secondary)
            }
            .help("Listening to the take for repeated lines, false starts and long pauses")
        } else {
            Button { scripts.openCleanup(take.id, in: scriptID) } label: {
                if titled {
                    Label("Clean Up", systemImage: "scissors")
                } else {
                    Image(systemName: "scissors")
                }
            }
            .help(take.cleanup?.reviewed == true
                  ? "Clean Up: look over the cuts again"
                  : "Clean Up: find repeated lines, false starts and long pauses, and check the cuts before finishing")
        }
    }
}

/// Under a take finished with Clean Up's cuts: how many, and a way to look them over.
struct CleanupNote: View {
    @EnvironmentObject var scripts: ScriptLibrary
    let take: ScriptLibrary.Take
    let scriptID: String

    var body: some View {
        if let plan = take.cleanup, let cuts = plan.finishedCuts, take.finished != nil, scripts.finishing[take.id] == nil {
            Button {
                scripts.openCleanup(take.id, in: scriptID)
            } label: {
                Text(plan.reviewed ? "Finished with \(cuts) cut\(cuts == 1 ? "" : "s")"
                     : "Finished with \(cuts) cut\(cuts == 1 ? "" : "s"), review")
                    .font(.caption)
                    .foregroundStyle(plan.reviewed ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("Open Clean Up to see the cuts, and untick any you want back")
        }
    }
}

/// Progress of "Finish All Best Takes": the first one to check, then the rest.
private struct BatchBanner: View {
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch scripts.batch {
            case .pilot(let title):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finishing \u{201C}\(title)\u{201D} first, so you can check it")
                }
                Button("Stop") { scripts.stopBatch() }
            case .awaitingApproval(let file, let remaining):
                Text("Check the first one before the rest").bold()
                Text("Watch it, then finish the other \(remaining) the same way.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Watch") { NSWorkspace.shared.open(file) }
                    Button("Looks Good, Finish \(remaining) More") { scripts.approveBatch() }
                        .buttonStyle(.borderedProminent)
                    Button("Stop") { scripts.stopBatch() }
                }
            case .running(let done, let total):
                HStack(spacing: 8) {
                    ProgressView(value: Double(done), total: Double(max(total, 1))).frame(maxWidth: 140)
                    Text("Finishing \(min(done + 1, total)) of \(total)…")
                }
                Button("Stop After This One") { scripts.stopBatch() }
            case .done(let finished, let failed):
                Text(finished == 0 && failed == 0 ? "Every best take is already finished."
                     : failed == 0 ? "Finished \(finished) video\(finished == 1 ? "" : "s")."
                     : "Finished \(finished), \(failed) couldn't be finished. Look for the orange warning on their takes.")
                HStack {
                    Button("Show Finished Videos") { NSWorkspace.shared.open(ScriptLibrary.finishedFolder) }
                    Button("Done") { scripts.dismissBatch() }
                }
            case nil:
                EmptyView()
            }
        }
        .font(.callout)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.accentColor.opacity(0.08))
    }
}
