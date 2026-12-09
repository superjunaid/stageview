import Foundation

/// Carries a tool call to StageView and brings back what happened.
public protocol AgentForwarding: AnyObject {
    func call(_ call: AgentCall) -> AgentReply
}

/// The MCP side of the helper: JSON-RPC 2.0 messages in, responses out, one per line on stdio.
/// Answers both eras of MCP: the `initialize` handshake (2025-11-25 and earlier) and the
/// stateless requests of 2026-07-28 (`server/discover`, protocol version in each request's `_meta`).
/// Tools are listed from `AgentCatalog` without StageView; calls go to StageView through the forwarder.
public final class MCPServer {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static var supportedVersions: [String] { modernVersions + legacyVersions }

    static let versionMeta = "io.modelcontextprotocol/protocolVersion"
    static let capabilitiesMeta = "io.modelcontextprotocol/clientCapabilities"
    static let serverInfoMeta = "io.modelcontextprotocol/serverInfo"
    public static let statusURI = "stageview://status"

    public enum ErrorCode {
        public static let parseError = -32700
        public static let invalidRequest = -32600
        public static let methodNotFound = -32601
        public static let invalidParams = -32602
        public static let internalError = -32603
        public static let resourceNotFound = -32002
        public static let unsupportedVersion = -32022
    }

    public static let instructions = """
        StageView is the studio app on this Mac: camera recording, a voice-following prompter, a backdrop screen \
        with backgrounds, slides, lower thirds, web overlays and PodGlue episodes. Call get_status first to see \
        what's happening. A person is usually on camera: don't start, stop or pause recordings, or send takes \
        to PodGlue, unless they asked. Nothing here deletes files.
        """

    private let forwarder: AgentForwarding
    private let version: String
    /// The version agreed in `initialize`, for a legacy client.
    public private(set) var negotiatedVersion: String?

    public init(forwarder: AgentForwarding, version: String) {
        self.forwarder = forwarder
        self.version = version
    }

    var serverInfo: JSONValue {
        ["name": "stageview", "title": "StageView", "version": .string(version)]
    }

    var capabilities: JSONValue {
        ["tools": ["listChanged": false], "resources": ["subscribe": false, "listChanged": false]]
    }

    // MARK: Messages

    /// One line in, the line to send back (nil for notifications).
    public func handle(line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let message = try? JSONValue.decode(Data(trimmed.utf8)) else {
            return Self.error(id: .null, code: ErrorCode.parseError, message: "Parse error: that line isn't JSON.").jsonString
        }
        if case .array(let batch) = message {
            // JSON-RPC batches (only 2025-03-26 clients send them).
            guard !batch.isEmpty else {
                return Self.error(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: empty batch.").jsonString
            }
            let replies = batch.compactMap(handle(message:))
            return replies.isEmpty ? nil : JSONValue.array(replies).jsonString
        }
        return handle(message: message)?.jsonString
    }

    public func handle(message: JSONValue) -> JSONValue? {
        guard case .object(let fields) = message else {
            return Self.error(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: not an object.")
        }
        let id = fields["id"]
        let isNotification = id == nil
        // A response from the client (we never send requests), or anything without a method.
        guard fields["jsonrpc"] == "2.0", let method = fields["method"]?.stringValue else {
            if isNotification, fields["method"] == nil { return nil }
            return Self.error(id: id ?? .null, code: ErrorCode.invalidRequest,
                              message: "Invalid Request: needs \"jsonrpc\": \"2.0\" and a method.")
        }
        if let id, !Self.validID(id) {
            return Self.error(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: id must be a string or number.")
        }
        let params = fields["params"] ?? [:]
        guard params.objectValue != nil || params.arrayValue != nil else {
            return isNotification ? nil : Self.error(id: id!, code: ErrorCode.invalidParams, message: "Invalid params: params must be an object.")
        }
        if isNotification { return nil }  // notifications/initialized, notifications/cancelled: nothing to answer.
        do {
            let result = try respond(method: method, params: params)
            return ["jsonrpc": "2.0", "id": id!, "result": result]
        } catch let failure as Failure {
            return Self.error(id: id!, code: failure.code, message: failure.message, data: failure.data)
        } catch {
            return Self.error(id: id!, code: ErrorCode.internalError, message: "Internal error: \(error.localizedDescription)")
        }
    }

    struct Failure: Error {
        let code: Int
        let message: String
        var data: JSONValue?
    }

    /// The request's era: modern when its `_meta` names a protocol version.
    private func modernVersion(_ params: JSONValue) throws -> String? {
        guard let meta = params["_meta"], let requested = meta[Self.versionMeta] else { return nil }
        guard let version = requested.stringValue else {
            throw Failure(code: ErrorCode.invalidParams, message: "Invalid params: \(Self.versionMeta) must be a string.")
        }
        guard Self.modernVersions.contains(version) else {
            if Self.legacyVersions.contains(version) { return nil }
            throw Failure(code: ErrorCode.unsupportedVersion, message: "Unsupported protocol version",
                          data: ["supported": .array(Self.supportedVersions.map(JSONValue.string)), "requested": .string(version)])
        }
        guard meta[Self.capabilitiesMeta]?.objectValue != nil else {
            throw Failure(code: ErrorCode.invalidParams, message: "Invalid params: \(Self.capabilitiesMeta) is required.")
        }
        return version
    }

    private func respond(method: String, params: JSONValue) throws -> JSONValue {
        if method == "initialize" { return initialize(params) }
        let modern = try modernVersion(params) != nil
        var result: [String: JSONValue]
        switch method {
        case "server/discover":
            result = [
                "supportedVersions": .array(Self.supportedVersions.map(JSONValue.string)),
                "capabilities": capabilities,
                "instructions": .string(Self.instructions),
            ]
            return .object(result.merging(["resultType": "complete", "_meta": [Self.serverInfoMeta: serverInfo]]) { $1 })
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": .array(AgentCatalog.tools.map(\.listing))]
        case "tools/call":
            result = try callTool(params)
        case "resources/list":
            result = ["resources": [[
                "uri": .string(Self.statusURI), "name": "status", "title": "StageView status",
                "description": "What StageView is doing right now (the same as the get_status tool).",
                "mimeType": "application/json",
            ]]]
        case "resources/templates/list":
            result = ["resourceTemplates": []]
        case "resources/read":
            result = try readResource(params, modern: modern)
        default:
            throw Failure(code: ErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
        if modern {
            result["resultType"] = "complete"
            result["_meta"] = [Self.serverInfoMeta: serverInfo]
        }
        return .object(result)
    }

    private func initialize(_ params: JSONValue) -> JSONValue {
        let requested = params["protocolVersion"]?.stringValue
        // The client's version when we speak it, or our newest handshake version.
        let version = requested.flatMap { Self.legacyVersions.contains($0) ? $0 : nil } ?? Self.legacyVersions[0]
        negotiatedVersion = version
        return [
            "protocolVersion": .string(version),
            "capabilities": capabilities,
            "serverInfo": serverInfo,
            "instructions": .string(Self.instructions),
        ]
    }

    private func callTool(_ params: JSONValue) throws -> [String: JSONValue] {
        guard let name = params["name"]?.stringValue else {
            throw Failure(code: ErrorCode.invalidParams, message: "Invalid params: tools/call needs a tool name.")
        }
        guard let tool = AgentCatalog.tool(named: name) else {
            throw Failure(code: ErrorCode.invalidParams, message: "Unknown tool: \(name)")
        }
        let arguments = params["arguments"] ?? [:]
        if let problem = AgentCatalog.problem(with: arguments, for: tool) {
            throw Failure(code: ErrorCode.invalidParams, message: "Invalid params: \(problem).")
        }
        let reply = forwarder.call(AgentCall(tool: name, arguments: arguments))
        var result: [String: JSONValue] = [
            "content": [["type": "text", "text": .string(reply.text)]],
            "isError": .bool(!reply.ok),
        ]
        if let data = reply.data, data.objectValue != nil { result["structuredContent"] = data }
        return result
    }

    private func readResource(_ params: JSONValue, modern: Bool) throws -> [String: JSONValue] {
        guard let uri = params["uri"]?.stringValue else {
            throw Failure(code: ErrorCode.invalidParams, message: "Invalid params: resources/read needs a uri.")
        }
        guard uri == Self.statusURI else {
            throw Failure(code: modern ? ErrorCode.invalidParams : ErrorCode.resourceNotFound,
                          message: "Resource not found", data: ["uri": .string(uri)])
        }
        let reply = forwarder.call(AgentCall(tool: "get_status"))
        guard reply.ok, let data = reply.data else {
            throw Failure(code: ErrorCode.internalError, message: reply.text)
        }
        return ["contents": [["uri": .string(uri), "mimeType": "application/json", "text": .string(data.jsonString)]]]
    }

    // MARK: Helpers

    static func validID(_ id: JSONValue) -> Bool {
        switch id {
        case .string, .int, .double: return true
        default: return false
        }
    }

    static func error(id: JSONValue, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        if let data { error["data"] = data }
        return ["jsonrpc": "2.0", "id": id, "error": .object(error)]
    }
}
