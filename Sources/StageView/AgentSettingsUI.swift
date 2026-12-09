import AppKit
import SwiftUI
import StageViewAgent

/// Settings → Remote: let AI agents on this Mac (Claude Desktop, Claude Code, any MCP client)
/// run StageView through the stageview-mcp helper, with ready-made setup for each.
struct AgentPanel: View {
    @ObservedObject var agents: AgentServer

    var body: some View {
        let helper = AgentSetupSnippets.helperURL()
        VStack(alignment: .leading, spacing: 10) {
            Text("AI Agents (MCP)").font(.headline).frame(maxWidth: .infinity)
            Toggle("Allow AI agents (MCP)", isOn: $agents.enabled)
                .toggleStyle(.switch)
            Text("Lets AI apps on this Mac, such as Claude Desktop and Claude Code, check and run StageView: "
                 + "recording, the prompter, backgrounds, slides, the look, overlays and PodGlue episodes. "
                 + "Only apps on this Mac can connect; nothing listens on the network.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(agents.status)
                .font(.callout)
                .foregroundStyle(agents.listeningPort == nil && agents.enabled ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            if agents.enabled {
                Text("Helper").font(.subheadline.bold())
                Text(helper.path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !FileManager.default.isExecutableFile(atPath: helper.path) {
                    Text("The helper isn't next to StageView. Build StageView with build.sh, or use a release.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HStack {
                    Button("Copy Claude Desktop Config") { copy(AgentSetupSnippets.claudeDesktopConfig(helper: helper.path)) }
                        .help("Paste into claude_desktop_config.json (Claude → Settings → Developer → Edit Config), then restart Claude.")
                    Button("Copy Claude Code Command") { copy(AgentSetupSnippets.claudeCodeCommand(helper: helper.path)) }
                        .help("Run in Terminal.")
                }
                Text("Other MCP apps: add a stdio server whose command is the helper above. StageView must be open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Where the helper is and how to add it to Claude Desktop and Claude Code.
enum AgentSetupSnippets {
    static let helperName = "stageview-mcp"
    static let serverName = "stageview"

    /// In the app bundle next to StageView (Contents/MacOS), or next to a `swift build` binary.
    static func helperURL(bundle: URL = Bundle.main.bundleURL, executable: URL? = Bundle.main.executableURL) -> URL {
        if bundle.pathExtension == "app" {
            return bundle.appendingPathComponent("Contents/MacOS/\(helperName)")
        }
        return (executable?.deletingLastPathComponent() ?? bundle).appendingPathComponent(helperName)
    }

    /// The whole claude_desktop_config.json for someone without one; others copy the entry.
    static func claudeDesktopConfig(helper: String) -> String {
        let config: [String: Any] = ["mcpServers": [serverName: ["command": helper]]]
        let data = (try? JSONSerialization.data(withJSONObject: config,
                                                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func claudeCodeCommand(helper: String) -> String {
        "claude mcp add \(serverName) -- \(shellQuoted(helper))"
    }

    /// As it is when the shell leaves it alone, else in single quotes.
    static func shellQuoted(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+:@%")
        if !text.isEmpty, text.unicodeScalars.allSatisfy(safe.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
