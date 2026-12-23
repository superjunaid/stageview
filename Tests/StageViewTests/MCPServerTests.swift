import XCTest
@testable import StageViewAgent

/// Records the calls it gets and answers with a set reply, in place of StageView.
final class RecordingForwarder: AgentForwarding {
    var calls: [AgentCall] = []
    var reply = AgentReply(ok: true, text: "Done.", data: ["mode": "record"])

    func call(_ call: AgentCall) -> AgentReply {
        calls.append(call)
        return reply
    }
}

final class MCPServerTests: XCTestCase {
    var forwarder: RecordingForwarder!
    var server: MCPServer!

    override func setUp() {
        forwarder = RecordingForwarder()
        server = MCPServer(forwarder: forwarder, version: "1.2.3")
    }

    /// Sends one line and decodes the one line that comes back.
    func send(_ line: String, file: StaticString = #filePath, line number: UInt = #line) -> JSONValue {
        guard let reply = server.handle(line: line) else {
            XCTFail("no reply", file: file, line: number)
            return .null
        }
        XCTAssertFalse(reply.contains("\n"), "stdio framing: one message per line", file: file, line: number)
        return (try? JSONValue.decode(Data(reply.utf8))) ?? .null
    }

    func request(_ method: String, id: JSONValue = 1, params: JSONValue? = nil) -> String {
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "id": id, "method": .string(method)]
        if let params { message["params"] = params }
        return JSONValue.object(message).jsonString
    }

    func errorCode(_ reply: JSONValue) -> Int? {
        if case .int(let code) = reply["error"]?["code"] { return code }
        return nil
    }

    // MARK: Framing and errors

    func testParseError() {
        let reply = send("{not json")
        XCTAssertEqual(errorCode(reply), -32700)
        XCTAssertEqual(reply["id"], .null)
        XCTAssertEqual(reply["jsonrpc"], "2.0")
    }

    func testInvalidRequests() {
        XCTAssertEqual(errorCode(send("[]")), -32600)
        XCTAssertEqual(errorCode(send("42")), -32600)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"1.0","id":1,"method":"ping"}"#)), -32600)
        XCTAssertEqual(errorCode(send(#"{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}"#)), -32600)
    }

    func testMethodNotFound() {
        let reply = send(request("prompts/frobnicate", id: "abc"))
        XCTAssertEqual(errorCode(reply), -32601)
        XCTAssertEqual(reply["id"], "abc", "the id comes back as sent")
    }

    func testNotificationsGetNoReply() {
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#))
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"no/such/notification"}"#))
        XCTAssertNil(server.handle(line: "   "))
    }

    func testBatch() throws {
        let line = "[\(request("ping", id: 1)),{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"},\(request("nope", id: 2))]"
        let reply = try XCTUnwrap(server.handle(line: line))
        let items = try XCTUnwrap(JSONValue.decode(Data(reply.utf8)).arrayValue)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0]["result"], [:])
        XCTAssertEqual(errorCode(items[1]), -32601)
    }

    func testPing() {
        XCTAssertEqual(send(request("ping", id: 7))["result"], [:])
    }

    // MARK: Handshake

    func testInitializeHandshake() {
        let reply = send(request("initialize", params: [
            "protocolVersion": "2025-06-18", "capabilities": [:],
            "clientInfo": ["name": "test", "version": "1"],
        ]))
        let result = reply["result"]
        XCTAssertEqual(result?["protocolVersion"], "2025-06-18", "a version we speak is echoed")
        XCTAssertEqual(result?["serverInfo"]?["name"], "stageview")
        XCTAssertEqual(result?["serverInfo"]?["version"], "1.2.3")
        XCTAssertNotNil(result?["capabilities"]?["tools"])
        XCTAssertNotNil(result?["capabilities"]?["resources"])
        XCTAssertNotNil(result?["instructions"]?.stringValue)
        XCTAssertEqual(server.negotiatedVersion, "2025-06-18")
    }

    func testInitializeWithUnknownVersionOffersOurNewestHandshakeVersion() {
        let reply = send(request("initialize", params: ["protocolVersion": "2099-01-01", "capabilities": [:]]))
        XCTAssertEqual(reply["result"]?["protocolVersion"], .string(MCPServer.legacyVersions[0]))
    }

    func testDiscoverAndModernRequests() {
        let meta: JSONValue = ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                               "io.modelcontextprotocol/clientCapabilities": [:]]
        let discover = send(request("server/discover", params: ["_meta": meta]))["result"]
        XCTAssertEqual(discover?["resultType"], "complete")
        XCTAssertTrue(discover?["supportedVersions"]?.arrayValue?.contains("2026-07-28") ?? false)
        XCTAssertEqual(discover?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"], "stageview")

        let list = send(request("tools/list", params: ["_meta": meta]))["result"]
        XCTAssertEqual(list?["resultType"], "complete")
        XCTAssertEqual(list?["tools"]?.arrayValue?.count, AgentCatalog.tools.count)

        // A legacy request has no resultType.
        XCTAssertNil(send(request("tools/list"))["result"]?["resultType"])
    }

    func testModernRequestProblems() {
        let unsupported = send(request("tools/list", params: ["_meta": [
            "io.modelcontextprotocol/protocolVersion": "1900-01-01", "io.modelcontextprotocol/clientCapabilities": [:]]]))
        XCTAssertEqual(errorCode(unsupported), -32022)
        XCTAssertEqual(unsupported["error"]?["data"]?["requested"], "1900-01-01")
        XCTAssertNotNil(unsupported["error"]?["data"]?["supported"]?.arrayValue)

        let noCapabilities = send(request("tools/list", params: ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]]))
        XCTAssertEqual(errorCode(noCapabilities), -32602)
    }

    // MARK: Tools

    func testEveryToolIsDescribedWithAValidSchema() throws {
        let tools = try XCTUnwrap(send(request("tools/list"))["result"]?["tools"]?.arrayValue)
        XCTAssertEqual(tools.count, AgentCatalog.tools.count)
        var names = Set<String>()
        for tool in tools {
            let name = try XCTUnwrap(tool["name"]?.stringValue)
            XCTAssertTrue(names.insert(name).inserted, "\(name) listed twice")
            XCTAssertNotNil(name.range(of: "^[a-z][a-z_]*$", options: .regularExpression), name)
            XCTAssertGreaterThan(tool["description"]?.stringValue?.count ?? 0, 15, "\(name) needs a description")
            XCTAssertNotNil(tool["title"]?.stringValue, name)
            let schema = try XCTUnwrap(tool["inputSchema"], name)
            XCTAssertEqual(schema["type"], "object", name)
            XCTAssertEqual(schema["additionalProperties"], false, name)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue, name)
            for (property, definition) in properties {
                XCTAssertTrue(["string", "boolean"].contains(definition["type"]?.stringValue ?? ""), "\(name).\(property)")
                XCTAssertNotNil(definition["description"]?.stringValue, "\(name).\(property) needs a description")
                if let values = definition["enum"]?.arrayValue { XCTAssertFalse(values.isEmpty) }
            }
            for required in schema["required"]?.arrayValue ?? [] {
                XCTAssertNotNil(properties[required.stringValue ?? ""], "\(name) requires an undefined \(required)")
            }
            XCTAssertEqual(tool["annotations"]?["destructiveHint"], false, "\(name): nothing deletes anything")
        }
        XCTAssertEqual(names, [
            "get_status", "set_mode", "start_recording", "stop_recording", "pause_recording", "resume_recording",
            "continue_last_take", "star_best_take", "get_take_cover", "get_take_cleanup", "get_take_trailer_plan", "list_scripts", "load_script", "rehearse", "restart_script",
            "show_prompter", "hide_prompter", "set_prompter_click_through", "list_backgrounds", "go_live",
            "next_background", "previous_background", "blackout", "clear_backdrop", "next_slide", "previous_slide",
            "set_look", "show_lower_third", "hide_lower_third", "set_overlay", "set_all_overlays", "list_episodes",
            "load_episode_script", "send_take_to_podglue",
        ])
        // Every schema is plain JSON that encodes and decodes the same.
        for tool in AgentCatalog.tools {
            XCTAssertEqual(try JSONValue.decode(tool.inputSchema.encoded()), tool.inputSchema)
        }
    }

    func testToolCallIsForwarded() {
        let reply = send(request("tools/call", params: ["name": "set_mode", "arguments": ["mode": "present"]]))
        XCTAssertEqual(forwarder.calls, [AgentCall(tool: "set_mode", arguments: ["mode": "present"])])
        XCTAssertEqual(reply["result"]?["isError"], false)
        XCTAssertEqual(reply["result"]?["content"]?.arrayValue?.first?["text"], "Done.")
        XCTAssertEqual(reply["result"]?["structuredContent"]?["mode"], "record")
    }

    func testToolFailureIsAResultNotAnError() {
        forwarder.reply = .failure("Nothing is recording.")
        let reply = send(request("tools/call", params: ["name": "stop_recording"]))
        XCTAssertNil(reply["error"])
        XCTAssertEqual(reply["result"]?["isError"], true)
        XCTAssertEqual(reply["result"]?["content"]?.arrayValue?.first?["text"], "Nothing is recording.")
    }

    func testInvalidToolCalls() {
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "format_disk"]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: [:]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "set_mode", "arguments": [:]]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "set_mode", "arguments": ["mode": "party"]]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "blackout", "arguments": ["on": "yes"]]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "get_status", "arguments": ["verbose": true]]))), -32602)
        XCTAssertEqual(errorCode(send(request("tools/call", params: ["name": "get_status", "arguments": "all"]))), -32602)
        XCTAssertTrue(forwarder.calls.isEmpty, "nothing invalid reaches StageView")
    }

    // MARK: Resources

    func testStatusResource() {
        let list = send(request("resources/list"))["result"]?["resources"]?.arrayValue
        XCTAssertEqual(list?.first?["uri"], .string(MCPServer.statusURI))

        let read = send(request("resources/read", params: ["uri": .string(MCPServer.statusURI)]))
        XCTAssertEqual(forwarder.calls.last?.tool, "get_status")
        let text = read["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertEqual(try? JSONValue.decode(Data(text.utf8)), ["mode": "record"])

        XCTAssertEqual(errorCode(send(request("resources/read", params: ["uri": "stageview://nope"]))), -32002)

        forwarder.reply = .failure("StageView isn't reachable.")
        XCTAssertEqual(errorCode(send(request("resources/read", params: ["uri": .string(MCPServer.statusURI)]))), -32603)
    }
}

final class FuzzyMatchTests: XCTestCase {
    let scripts = [
        FuzzyMatch.Candidate(id: "/s/intro.md", name: "Welcome to the Course", aliases: ["intro"]),
        FuzzyMatch.Candidate(id: "/s/lesson-1.md", name: "Lesson 1: Lighting", aliases: ["lesson-1"]),
        FuzzyMatch.Candidate(id: "/s/lesson-2.md", name: "Lesson 2: Sound", aliases: ["lesson-2"]),
        FuzzyMatch.Candidate(id: "/s/outro.md", name: "Thanks for Watching", aliases: ["outro"]),
    ]

    func found(_ query: String) -> String? {
        if case .found(let match) = FuzzyMatch.find(query, in: scripts) { return match.id }
        return nil
    }

    func testExactIDAndName() {
        XCTAssertEqual(found("/s/outro.md"), "/s/outro.md")
        XCTAssertEqual(found("welcome to the course"), "/s/intro.md")
        XCTAssertEqual(found("Lesson 2 - Sound"), "/s/lesson-2.md", "punctuation and case don't matter")
        XCTAssertEqual(found("intro"), "/s/intro.md", "the file name works too")
    }

    func testPartsOfTheName() {
        XCTAssertEqual(found("lighting"), "/s/lesson-1.md")
        XCTAssertEqual(found("thanks"), "/s/outro.md")
        XCTAssertEqual(found("course welcome"), "/s/intro.md", "words in any order")
    }

    func testTypos() {
        XCTAssertEqual(found("Lightnig"), "/s/lesson-1.md")
        XCTAssertEqual(found("Thanks for wacthing"), "/s/outro.md")
    }

    func testAmbiguousGivesCandidates() {
        guard case .ambiguous(let matches) = FuzzyMatch.find("lesson", in: scripts) else { return XCTFail("not ambiguous") }
        XCTAssertEqual(Set(matches.map(\.id)), ["/s/lesson-1.md", "/s/lesson-2.md"])
    }

    func testNoMatch() {
        guard case .none = FuzzyMatch.find("quarterly taxes", in: scripts) else { return XCTFail("matched") }
        guard case .none = FuzzyMatch.find("", in: scripts) else { return XCTFail("matched") }
    }

    func testDistance() {
        XCTAssertTrue(FuzzyMatch.closeEnough("capitol", "capital"))
        XCTAssertTrue(FuzzyMatch.closeEnough("sound", "suond"))
        XCTAssertTrue(FuzzyMatch.closeEnough("sound", "sounds"))
        XCTAssertFalse(FuzzyMatch.closeEnough("sound", "round up"))
        XCTAssertFalse(FuzzyMatch.closeEnough("lesson", "lemon"))
    }
}
