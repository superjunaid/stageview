import Foundation

/// Turns a PodGlue episode script into the prompter's own markdown, so it follows the same rules
/// as a script file: the episode title and section titles are headings, `script` blocks are read
/// aloud, and `reference` blocks (and cues) are `>` notes, shown but never read.
enum PodGlueScriptMapper {
    static func markdown(for script: PodGlueEpisodeScript, title: String) -> String {
        "# \(oneLine(title.isEmpty ? script.title : title))\n" + markdown(for: script.sections)
    }

    /// The sections alone, each starting on a new paragraph.
    static func markdown(for sections: [PodGlueEpisodeScript.Section]) -> String {
        var out: [String] = []
        for section in sections {
            let heading = oneLine(section.title)
            if !heading.isEmpty { out += ["", "## \(heading)"] }
            for block in section.blocks {
                var lines: [String] = []
                if let cue = block.cue.map(oneLine), !cue.isEmpty { lines.append("> \(cue)") }
                let text = block.text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
                switch block.tone {
                case .script:
                    lines += text.map(escaped)
                case .reference:
                    lines += text.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { "> \($0)" }
                }
                if lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                    out += [""] + lines
                }
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    static func prompterScript(for script: PodGlueEpisodeScript, title: String) -> PrompterScript {
        PrompterScript(markdown: markdown(for: script, title: title), fallbackTitle: title.isEmpty ? script.title : title)
    }

    private static func oneLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A read line that happens to start like a heading, note or rule is kept as words to read.
    private static func escaped(_ line: String) -> String {
        if line.range(of: #"^\s*(#|>|([-*_])(\s*\2){2,}\s*$)"#, options: .regularExpression) != nil {
            return "\\" + line.trimmingCharacters(in: .whitespaces)
        }
        return line
    }
}

/// Filling the lower third from an episode's guest without undoing what the host typed: a field
/// is filled only when it's empty or still shows what StageView itself put there last time.
enum LowerThirdPrefill {
    struct Text: Equatable {
        var title: String
        var subtitle: String
    }

    /// The new field values, given what's there now and what StageView filled in before (if anything).
    static func apply(current: Text, previouslyFilled: Text?, guest: PodGlueGuestCard) -> Text {
        // PodGlue says what goes in the lower third; an older reply has just the name and headline.
        let title = guest.lowerThird?.name ?? guest.name
        let subtitle = guest.lowerThird == nil ? guest.headline : guest.lowerThird?.subtitle
        let new = Text(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                       subtitle: (subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        func pick(_ now: String, _ before: String?, _ fill: String) -> String {
            now.isEmpty || now == before ? fill : now
        }
        return Text(title: pick(current.title, previouslyFilled?.title, new.title),
                    subtitle: pick(current.subtitle, previouslyFilled?.subtitle, new.subtitle))
    }
}
