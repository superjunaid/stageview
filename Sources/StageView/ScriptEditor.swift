import AppKit
import SwiftUI

/// A script being written or edited inside StageView. The title is the file's `# Heading`
/// line, the rest is what gets read. New scripts are named after their title when saved.
final class ScriptDraft: ObservableObject, Identifiable {
    let id = UUID()
    /// Nil for a new script that hasn't been saved yet.
    let url: URL?
    @Published var title: String
    @Published var text: String
    /// Why the last save failed.
    @Published var error: String?
    private let originalTitle: String
    private let hadHeading: Bool

    init(url: URL?) {
        self.url = url
        let contents = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let lines = contents.components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[first].hasPrefix("# ") {
            let heading = String(lines[first].dropFirst(2)).trimmingCharacters(in: .whitespaces)
            title = heading
            originalTitle = heading
            text = lines[(first + 1)...].joined(separator: "\n").trimmingCharacters(in: .newlines)
            hadHeading = true
        } else {
            let name = url?.deletingPathExtension().lastPathComponent ?? ""
            title = name
            originalTitle = name
            text = contents
            hadHeading = false
        }
    }

    var isNew: Bool { url == nil }

    /// What goes in the file. A plain text file without a heading stays that way unless its title changed.
    var contents: String {
        let title = title.trimmingCharacters(in: .whitespaces)
        let body = text.trimmingCharacters(in: .newlines)
        if hadHeading || isNew || title != originalTitle {
            return "# \(title)\n\n\(body)\n"
        }
        return body + "\n"
    }
}

extension ScriptLibrary {
    /// Where new scripts go when no folder has been chosen yet.
    static var defaultFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView Scripts", isDirectory: true)
    }

    func newScript() {
        draft = ScriptDraft(url: nil)
    }

    func edit(_ entry: Entry) {
        draft = ScriptDraft(url: entry.url)
    }

    /// Writes the draft and opens it. Returns an error message if it couldn't be saved.
    func save(_ draft: ScriptDraft) -> String? {
        let title = draft.title.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return "Give the script a title." }
        let url: URL
        if let existing = draft.url {
            url = existing
        } else {
            if folder == nil {
                try? FileManager.default.createDirectory(at: Self.defaultFolder, withIntermediateDirectories: true)
                choose(Self.defaultFolder)
            }
            guard let folder else { return "Choose a scripts folder first." }
            // Never overwrite another script: "Title 2.md", "Title 3.md"…
            let name = Self.fileSafe(title).isEmpty ? "Script" : Self.fileSafe(title)
            var candidate = folder.appendingPathComponent("\(name).md")
            var number = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                candidate = folder.appendingPathComponent("\(name) \(number).md")
                number += 1
            }
            url = candidate
        }
        do {
            try draft.contents.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return "Couldn\u{2019}t save the script: \(error.localizedDescription)"
        }
        reload()
        let id = url.resolvingSymlinksInPath().path
        // reload() already refreshed the open script if it was this one.
        if selectedID != id { selectedID = id }
        self.draft = nil
        return nil
    }

    /// Moves a script to the Trash (recoverable from there), after asking.
    func confirmDelete(_ entry: Entry) {
        let alert = NSAlert()
        alert.messageText = "Move \u{201C}\(entry.title)\u{201D} to the Trash?"
        let takes = takes(for: entry)
        alert.informativeText = takes > 0
            ? "Its \(takes) recording\(takes == 1 ? "" : "s") stay in Movies. You can get the script back from the Trash."
            : "You can get it back from the Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if selectedID == entry.id { selectedID = nil }
        try? FileManager.default.trashItem(at: entry.url, resultingItemURL: nil)
        reload()
    }
}

/// The editor sheet: a title and the script, in a large comfortable font.
struct ScriptEditorSheet: View {
    @EnvironmentObject var scripts: ScriptLibrary
    @ObservedObject var draft: ScriptDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "New Script" : "Edit Script").font(.title2.bold())
            TextField("Title (also the name of the recording)", text: $draft.title)
                .textFieldStyle(.roundedBorder)
                .font(.title3)
            TextEditor(text: $draft.text)
                .font(.system(size: 17))
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
            Text("Type or paste what you'll say. Lines starting with # or > show on the prompter as notes and aren\u{2019}t read.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if let error = draft.error {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
                Spacer()
                Button("Cancel", role: .cancel) { scripts.draft = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { draft.error = scripts.save(draft) }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 640)
    }
}
