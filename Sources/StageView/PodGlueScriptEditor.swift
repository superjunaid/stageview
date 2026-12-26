import SwiftUI

// Editing a PodGlue episode's script in StageView and saving it back.

/// A PodGlue script being edited: every block's words on their own, so the sections, notes and
/// cues around them go back exactly as they came.
final class PodGlueScriptDraft: ObservableObject, Identifiable {
    struct Part: Identifiable, Equatable {
        let id = UUID()
        /// Which section it's in.
        let section: Int
        let tone: PodGlueEpisodeScript.Block.Tone
        let cue: String?
        var text: String
    }

    struct Conflict: Equatable {
        /// The script in PodGlue now; nil when it was removed.
        let current: PodGlueEpisodeScript?
    }

    let id = UUID()
    let episodeID: String
    let episodeTitle: String
    /// The script's own title, when it isn't just the episode's. Kept as it is.
    let scriptTitle: String?
    /// Built from the episode's Blueprint: saving makes a script of its own.
    let fromBlueprint: Bool
    let isNew: Bool
    /// The version the edit started from.
    var version: String
    let sectionTitles: [String]
    @Published var parts: [Part]
    @Published var saving = false
    /// Why the last save failed.
    @Published var error: String?
    /// The script changed in PodGlue meanwhile: both versions are shown.
    @Published var conflict: Conflict?
    @Published var askingToDiscard = false
    private let original: [Part]

    /// Nil when the script can't be saved back (PodGlue didn't say which version it is).
    init?(episode: PodGlueEpisode, script: PodGlueEpisodeScript?) {
        episodeID = episode.id
        episodeTitle = episode.title
        isNew = script == nil
        fromBlueprint = script?.source == "blueprint"
        scriptTitle = script.flatMap { $0.title.isEmpty || $0.title == episode.title ? nil : $0.title }
        let start: [Part]
        if let script {
            guard let version = script.version else { return nil }
            self.version = version
            sectionTitles = script.sections.map(\.title)
            start = script.sections.enumerated().flatMap { index, section in
                section.blocks.map { Part(section: index, tone: $0.tone, cue: $0.cue, text: $0.text) }
            }
        } else {
            version = PodGlueEpisodeScript.newVersion
            sectionTitles = [""]
            start = [Part(section: 0, tone: .script, cue: nil, text: "")]
        }
        parts = start
        original = start
    }

    var sections: [PodGlueEpisodeScript.Section] {
        sectionTitles.enumerated().map { index, title in
            .init(title: title, blocks: parts.filter { $0.section == index }.map { .init(tone: $0.tone, cue: $0.cue, text: $0.text) })
        }
    }

    var hasChanges: Bool { parts != original }

    /// More words to read, at the end of the last section.
    func addText() {
        parts.append(Part(section: max(sectionTitles.count - 1, 0), tone: .script, cue: nil, text: ""))
    }

    /// The section's title goes above its first block.
    func heading(before part: Part) -> String? {
        guard parts.first(where: { $0.section == part.section })?.id == part.id, sectionTitles.indices.contains(part.section),
              !sectionTitles[part.section].isEmpty else { return nil }
        return sectionTitles[part.section]
    }
}

extension PodGlueStudio {
    static let readingMessage = "This can't be changed while recording. Your edit is kept here; save it once you've stopped."

    /// Opens the open episode's script in the editor. Not while recording: it's being read.
    func editScript() {
        guard isSignedIn, scriptDraft == nil, let episode, openEpisodeID != nil else { return }
        guard !recordingInProgress() else { return }
        guard let draft = PodGlueScriptDraft(episode: episode, script: episodeScript) else {
            episodeMessage = "This script can't be saved back to PodGlue, so it can't be edited here."
            return
        }
        scriptDraft = draft
    }

    /// Edits an episode from the list, opening it first if it isn't open.
    func editScript(of summary: PodGlueEpisodeSummary) {
        guard !recordingInProgress() else { return }
        if loadingEpisodeID == summary.id {
            editWhenOpen = summary.id
        } else if openEpisodeID == summary.id {
            editScript()
        } else {
            editWhenOpen = summary.id
            open(summary)
        }
    }

    /// Saves the edit over the version it started from. Whatever goes wrong, the draft stays open
    /// with everything typed in it.
    @MainActor @discardableResult
    func save(_ draft: PodGlueScriptDraft) -> Task<Void, Never>? {
        guard !draft.saving else { return nil }
        guard !recordingInProgress() else {
            draft.error = Self.readingMessage
            return nil
        }
        let mine = PodGlueEpisodeScript.stored(draft.sections)
        guard !mine.isEmpty else {
            draft.error = "There's nothing to save yet."
            return nil
        }
        guard let api, isSignedIn else {
            draft.error = "You're signed out of PodGlue. Sign in again in Settings, PodGlue, then save. Your edit is kept here."
            return nil
        }
        draft.saving = true
        draft.error = nil
        return Task { @MainActor [weak self] in
            defer { draft.saving = false }
            do {
                switch try await api.saveScript(episode: draft.episodeID, version: draft.version, title: draft.scriptTitle,
                                                sections: draft.sections) {
                case .saved(let script):
                    self?.finishEditing(draft, with: script)
                case .changed(let current?) where PodGlueEpisodeScript.stored(current.sections) == mine:
                    // An earlier try did get through, or someone made the same change.
                    self?.finishEditing(draft, with: current)
                case .changed(let current):
                    draft.conflict = .init(current: current)
                }
            } catch {
                draft.error = "Couldn't save: \(error.localizedDescription) Your edit is kept here."
            }
        }
    }

    /// Both versions were shown: save this one over PodGlue's.
    @MainActor @discardableResult
    func keepMine(_ draft: PodGlueScriptDraft) -> Task<Void, Never>? {
        guard let conflict = draft.conflict, !recordingInProgress() else { return nil }
        draft.version = conflict.current?.version ?? PodGlueEpisodeScript.newVersion
        draft.conflict = nil
        return save(draft)
    }

    /// Both versions were shown: use PodGlue's, and let this edit go.
    func usePodGlues(_ draft: PodGlueScriptDraft) {
        guard let current = draft.conflict?.current else { return }
        finishEditing(draft, with: current)
    }

    func closeEditor(_ draft: PodGlueScriptDraft, discard: Bool = false) {
        if draft.hasChanges, !discard {
            draft.askingToDiscard = true
        } else if scriptDraft === draft {
            scriptDraft = nil
        }
    }

    /// The script is settled: close the editor and put it on the prompter, once nothing is recording.
    private func finishEditing(_ draft: PodGlueScriptDraft, with script: PodGlueEpisodeScript) {
        if scriptDraft === draft { scriptDraft = nil }
        guard openEpisodeID == draft.episodeID else { return }
        episodeScript = script
        episodeMessage = nil
        if recordingInProgress() { scriptWaiting = true } else { showOnPrompter() }
    }

    /// A recording ended: an edit saved during it can go on the prompter now.
    func showWaitingScript() {
        guard scriptWaiting else { return }
        scriptWaiting = false
        showOnPrompter()
    }

    private func showOnPrompter() {
        guard let episode, let episodeScript, let id = openEpisodeID else { return }
        scripts?.updateExternal(Self.scriptID(id), script: PodGlueScriptMapper.prompterScript(for: episodeScript, title: episode.title))
    }
}

// MARK: - Views

/// "Edit Script" on the open episode's card.
struct EditPodGlueScriptButton: View {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var camera: CameraController

    var body: some View {
        Button { podglue.editScript() } label: { Image(systemName: "square.and.pencil") }
            .buttonStyle(.borderless)
            .disabled(camera.isRecording || camera.countdown != nil)
            .help(camera.isRecording ? "The script can't be edited while recording" : "Edit Script: change the words and save them to PodGlue")
    }
}

struct PodGlueScriptSheetHost: ViewModifier {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var camera: CameraController

    func body(content: Content) -> some View {
        content.sheet(item: $podglue.scriptDraft) { draft in
            PodGlueScriptSheet(draft: draft)
                .environmentObject(podglue)
                .environmentObject(camera)
                .interactiveDismissDisabled()
        }
    }
}

/// The editor for a PodGlue script: the same sheet as a script in the folder, with each block of
/// words on its own under its section, and notes marked as not read.
struct PodGlueScriptSheet: View {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var camera: CameraController
    @ObservedObject var draft: PodGlueScriptDraft

    var body: some View {
        Group {
            if let conflict = draft.conflict {
                PodGlueScriptConflict(draft: draft, current: conflict.current)
            } else {
                editor
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 640)
        .alert("Discard your changes?", isPresented: $draft.askingToDiscard) {
            Button("Discard Changes", role: .destructive) { podglue.closeEditor(draft, discard: true) }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("What you typed hasn't been saved to PodGlue.")
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(draft.isNew ? "New Script" : "Edit Script").font(.title2.bold())
                Text("\(draft.episodeTitle), in PodGlue").foregroundStyle(.secondary).lineLimit(1)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach($draft.parts) { $part in
                        if let heading = draft.heading(before: part) {
                            Text(heading).font(.headline).padding(.top, 4)
                        }
                        ScriptPartEditor(part: $part)
                    }
                    Button { draft.addText() } label: { Label("Add Text", systemImage: "plus") }
                        .buttonStyle(.borderless)
                        .help("More words to read, at the end of the script")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
            .disabled(draft.saving || camera.isRecording)
            Text(footer).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let message = camera.isRecording ? PodGlueStudio.readingMessage : draft.error {
                    Text(message).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if draft.saving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { podglue.closeEditor(draft) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.saving)
                Button("Save to PodGlue") { podglue.save(draft) }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.saving || camera.isRecording)
            }
        }
    }

    private var footer: String {
        let base = "Notes show on the prompter and aren\u{2019}t read. Empty a block to remove it."
        return draft.fromBlueprint
            ? base + " This script comes from the episode\u{2019}s Blueprint; once you save, the episode keeps this one, and later Blueprint changes won\u{2019}t show in it."
            : base
    }
}

/// One block: its cue, and its words in a box that grows with them.
private struct ScriptPartEditor: View {
    @Binding var part: PodGlueScriptDraft.Part

    var body: some View {
        let note = part.tone == .reference
        VStack(alignment: .leading, spacing: 3) {
            if note || part.cue != nil {
                Text([note ? "Note" : nil, part.cue].compactMap { $0 }.joined(separator: ": "))
                    .font(.caption.bold())
                    .foregroundStyle(Color.cyan.opacity(0.9))
            }
            // The text underneath sizes the box; the editor on top shares its margins.
            Text(part.text.isEmpty || part.text.hasSuffix("\n") ? part.text + " " : part.text)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .topLeading)
                .opacity(0)
                .overlay {
                    TextEditor(text: $part.text)
                        .scrollContentBackground(.hidden)
                        .scrollDisabled(true)
                }
                .font(.system(size: note ? 14 : 17))
                .lineSpacing(4)
                .padding(6)
                .background(Color.secondary.opacity(note ? 0.05 : 0.1), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// The script changed in PodGlue while it was being edited here: both, side by side, and a choice.
private struct PodGlueScriptConflict: View {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var camera: CameraController
    @ObservedObject var draft: PodGlueScriptDraft
    let current: PodGlueEpisodeScript?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("This script changed in PodGlue").font(.title2.bold())
                Text(current == nil ? "Someone removed it since you opened it. Nothing has been saved yet."
                     : "Someone saved another version since you opened it. Nothing has been saved yet.")
                    .foregroundStyle(.secondary)
            }
            let mine = ScriptComparison.lines(draft.sections), theirs = ScriptComparison.lines(current?.sections ?? [])
            HStack(alignment: .top, spacing: 12) {
                column("Yours", mine, other: theirs)
                column("In PodGlue now", theirs, other: mine)
            }
            Text("Lines that differ are marked.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Back to Editing") { draft.conflict = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if current != nil {
                    Button("Use PodGlue\u{2019}s") { podglue.usePodGlues(draft) }
                        .help("Lets your edit go and keeps the script as it is in PodGlue")
                }
                Button("Keep Mine") { podglue.keepMine(draft) }
                    .buttonStyle(.borderedProminent)
                    .disabled(camera.isRecording)
                    .help("Saves your version over the one in PodGlue")
            }
        }
    }

    private func column(_ title: String, _ lines: [ScriptComparison.Line], other: [ScriptComparison.Line]) -> some View {
        let text = lines.isEmpty ? AttributedString("No script.") : ScriptComparison.marked(lines, against: other)
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ScrollView {
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
        }
        .frame(maxWidth: .infinity)
    }
}

/// Two versions of a script as lines to read side by side (pure, tested).
enum ScriptComparison {
    struct Line: Hashable {
        enum Kind { case heading, note, read }
        let kind: Kind
        let text: String
    }

    static func lines(_ sections: [PodGlueEpisodeScript.Section]) -> [Line] {
        PodGlueEpisodeScript.stored(sections).flatMap { section -> [Line] in
            (section.title.isEmpty ? [] : [Line(kind: .heading, text: section.title)]) + section.blocks.flatMap { block -> [Line] in
                let words = block.text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                return (block.cue.map { [Line(kind: .note, text: $0)] } ?? [])
                    + words.map { Line(kind: block.tone == .reference ? .note : .read, text: $0) }
            }
        }
    }

    /// Which lines aren't the same in the other version, in order.
    static func changed(_ lines: [Line], against other: [Line]) -> Set<Int> {
        Set(lines.difference(from: other).insertions.map { change in
            switch change {
            case .insert(let offset, _, _), .remove(let offset, _, _): offset
            }
        })
    }

    static func marked(_ lines: [Line], against other: [Line]) -> AttributedString {
        let changed = changed(lines, against: other)
        var result = AttributedString()
        for (index, line) in lines.enumerated() {
            var piece = AttributedString(line.text)
            switch line.kind {
            case .heading: piece.font = .headline
            case .note: piece.foregroundColor = .cyan
            case .read: break
            }
            if changed.contains(index) { piece.backgroundColor = Color.yellow.opacity(0.3) }
            result += (index == 0 ? AttributedString() : AttributedString("\n\n")) + piece
        }
        return result
    }
}
