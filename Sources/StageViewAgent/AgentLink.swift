import Foundation

/// How the MCP helper reaches StageView: one HTTP request per tool call, on this Mac only
/// (127.0.0.1), carrying the agent key StageView keeps in its preferences.
public enum AgentLink {
    /// Next to the phone remote's 8686. Only ever bound to 127.0.0.1.
    public static let defaultPort: UInt16 = 8687
    public static let path = "/mcp/call"
    /// A custom header, so a web page in a browser can't send it without a CORS preflight,
    /// which StageView never answers.
    public static let keyHeader = "X-StageView-Agent-Key"

    /// Preferences StageView writes and the helper reads (both run as the same user).
    public static let enabledKey = "agentsEnabled"
    public static let keyKey = "agentKey"
    /// StageView's preferences: the app's bundle id, or the executable's name for `swift run`.
    public static let preferenceDomains = ["com.podglue.stageview", "StageView"]

    /// Environment overrides for the helper (tests and development).
    public static let portEnvironment = "STAGEVIEW_MCP_PORT"
    public static let keyEnvironment = "STAGEVIEW_MCP_KEY"
    public static let launchEnvironment = "STAGEVIEW_MCP_LAUNCH"
    public static let launchArgument = "--launch"

    public static let setupHint = "Open StageView and turn on Settings → Remote → Allow AI agents (MCP)."

    /// 32 characters from 31 (no look-alikes): about 158 bits.
    public static func makeKey() -> String {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<32).map { _ in alphabet[Int(generator.next(upperBound: UInt(alphabet.count)))] })
    }

    /// Compares keys in time that doesn't depend on where they differ.
    public static func keysMatch(_ given: String?, _ expected: String) -> Bool {
        guard let given, !expected.isEmpty else { return false }
        let a = Array(given.utf8), b = Array(expected.utf8)
        var difference = UInt8(a.count == b.count ? 0 : 1)
        for i in 0..<max(a.count, b.count) {
            difference |= (i < a.count ? a[i] : 0) ^ (i < b.count ? b[i] : 0)
        }
        return difference == 0
    }
}

/// A tool call, from the helper to StageView.
public struct AgentCall: Codable, Equatable, Sendable {
    public let tool: String
    public let arguments: JSONValue

    public init(tool: String, arguments: JSONValue = [:]) {
        self.tool = tool
        self.arguments = arguments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tool = try container.decode(String.self, forKey: .tool)
        arguments = try container.decodeIfPresent(JSONValue.self, forKey: .arguments) ?? [:]
    }
}

/// What StageView did: words for the agent, and the details (status, lists) as JSON.
public struct AgentReply: Codable, Equatable, Sendable {
    /// False when it didn't happen (nothing to pause, no such script, StageView not reachable).
    public let ok: Bool
    public let text: String
    public let data: JSONValue?

    public init(ok: Bool, text: String, data: JSONValue? = nil) {
        self.ok = ok
        self.text = text
        self.data = data
    }

    public static func failure(_ text: String, data: JSONValue? = nil) -> AgentReply {
        AgentReply(ok: false, text: text, data: data)
    }
}
