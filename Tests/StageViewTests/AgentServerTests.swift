import Network
import XCTest
import StageViewAgent
@testable import StageView

/// The loopback listener StageView runs for AI agents: who it lets in, and what the helper says
/// when it can't get through.
final class AgentServerTests: XCTestCase {
    func request(_ text: String) -> HTTPRequest {
        HTTPRequest(Data(text.utf8))!
    }

    func call(key: String?, path: String = "/mcp/call", method: String = "POST", extra: String = "",
              body: String = #"{"tool":"get_status","arguments":{}}"#) -> HTTPRequest {
        let keyLine = key.map { "X-StageView-Agent-Key: \($0)\r\n" } ?? ""
        return request("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:8687\r\n\(keyLine)\(extra)Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
    }

    func status(_ decision: AgentServer.Decision) -> Int? {
        if case .reject(let response) = decision { return response.status }
        return nil
    }

    func testKeyRequired() {
        let key = AgentLink.makeKey()
        XCTAssertEqual(status(AgentServer.check(call(key: nil), key: key)), 403)
        XCTAssertEqual(status(AgentServer.check(call(key: "wrong"), key: key)), 403)
        XCTAssertEqual(status(AgentServer.check(call(key: String(key.dropLast())), key: key)), 403)
        guard case .call(let agentCall) = AgentServer.check(call(key: key), key: key) else { return XCTFail("refused") }
        XCTAssertEqual(agentCall, AgentCall(tool: "get_status"))
    }

    func testOnlyTheCallEndpoint() {
        let key = AgentLink.makeKey()
        XCTAssertEqual(status(AgentServer.check(call(key: key, path: "/api/command"), key: key)), 404, "not the phone remote's API")
        XCTAssertEqual(status(AgentServer.check(call(key: key, method: "GET"), key: key)), 405)
        XCTAssertEqual(status(AgentServer.check(call(key: key, body: "nope"), key: key)), 400)
        XCTAssertEqual(status(AgentServer.check(call(key: key, extra: "Origin: https://example.com\r\n"), key: key)), 403,
                       "web pages are turned away")
    }

    func testKeys() {
        let a = AgentLink.makeKey(), b = AgentLink.makeKey()
        XCTAssertEqual(a.count, 32)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(AgentLink.keysMatch(a, a))
        XCTAssertFalse(AgentLink.keysMatch(a, b))
        XCTAssertFalse(AgentLink.keysMatch("", ""), "an empty key never matches")
        XCTAssertFalse(AgentLink.keysMatch(nil, a))
    }

    func testListensOnLoopbackOnly() {
        let parameters = AgentServer.parameters(port: 8687)
        guard case .hostPort(let host, let port) = parameters.requiredLocalEndpoint else { return XCTFail("no local endpoint") }
        XCTAssertEqual(host, .ipv4(.loopback))
        XCTAssertEqual(port.rawValue, 8687)
        XCTAssertTrue(parameters.acceptLocalOnly)
        XCTAssertTrue(AgentServer.isLoopback(.hostPort(host: .ipv4(.loopback), port: 1)))
        XCTAssertTrue(AgentServer.isLoopback(.hostPort(host: .ipv6(.loopback), port: 1)))
        XCTAssertFalse(AgentServer.isLoopback(.hostPort(host: .ipv4(IPv4Address("203.0.113.20")!), port: 1)))
    }

    func testOffByDefaultAndRemembered() {
        let defaults = TestDefaults.fresh("agents")
        let server = AgentServer(defaults: defaults, port: 0) { _ in .failure("unused") }
        XCTAssertFalse(server.enabled)
        XCTAssertEqual(defaults.string(forKey: AgentLink.keyKey), server.key, "the helper reads the key from here")
        XCTAssertEqual(AgentLink.enabledKey, "agentsEnabled")
        XCTAssertEqual(AgentLink.keyKey, "agentKey")
        server.enabled = true
        XCTAssertTrue(defaults.bool(forKey: AgentLink.enabledKey))
        server.enabled = false
        let again = AgentServer(defaults: defaults, port: 0) { _ in .failure("unused") }
        XCTAssertEqual(again.key, server.key, "the key stays the same between launches")
    }

    /// The remote's actions and the agent server are separate: turning agents on leaves the phone
    /// remote's setting alone.
    func testIndependentOfThePhoneRemote() {
        let defaults = TestDefaults.fresh("agents-remote")
        let server = AgentServer(defaults: defaults, port: 0) { _ in .failure("unused") }
        server.enabled = true
        XCTAssertNil(defaults.object(forKey: RemoteServer.enabledKey))
        server.enabled = false
    }

    // MARK: Over a real socket

    /// Starts a server on a free loopback port and waits until it listens.
    func startServer(handler: @escaping AgentServer.Handler) -> AgentServer {
        let server = AgentServer(defaults: TestDefaults.fresh("agents-live"), port: 0, handler: handler)
        server.enabled = true
        let ready = expectation(description: "listening")
        var cancellable: AnyObject? = server.$listeningPort.sink { if $0 != nil { ready.fulfill() } }
        wait(for: [ready], timeout: 10)
        cancellable = nil
        _ = cancellable
        return server
    }

    /// Runs the forwarder off the main thread (the server answers on it) and waits.
    func forward(_ forwarder: HTTPAgentForwarder, _ agentCall: AgentCall) -> AgentReply {
        let done = expectation(description: "reply")
        var reply: AgentReply?
        DispatchQueue.global().async {
            reply = forwarder.call(agentCall)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return reply ?? .failure("no reply")
    }

    func testCallsGoThroughWithTheKey() throws {
        var seen: [AgentCall] = []
        let server = startServer { call in
            seen.append(call)
            return AgentReply(ok: true, text: "Blacked out.", data: ["blackout": true])
        }
        defer { server.enabled = false }
        let port = try XCTUnwrap(server.listeningPort)

        let good = HTTPAgentForwarder(port: port, setup: { AgentSetup(enabled: true, key: server.key) })
        let reply = forward(good, AgentCall(tool: "blackout", arguments: ["on": true]))
        XCTAssertEqual(reply, AgentReply(ok: true, text: "Blacked out.", data: ["blackout": true]))
        XCTAssertEqual(seen, [AgentCall(tool: "blackout", arguments: ["on": true])])

        let bad = HTTPAgentForwarder(port: port, setup: { AgentSetup(enabled: true, key: AgentLink.makeKey()) })
        let refused = forward(bad, AgentCall(tool: "blackout", arguments: ["on": false]))
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.text.contains("didn't accept the agent key"), refused.text)
        XCTAssertEqual(seen.count, 1, "a wrong key never reaches the studio")
    }

    func testNotReachableFromTheNetwork() throws {
        let server = startServer { _ in AgentReply(ok: true, text: "hi") }
        defer { server.enabled = false }
        let port = try XCTUnwrap(server.listeningPort)
        guard let ip = RemoteServer.localIPv4() else { throw XCTSkip("This Mac has no network address to try.") }
        let connection = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let settled = expectation(description: "connection settles")
        var connected = false
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: connected = true; settled.fulfill()
            case .failed, .waiting: settled.fulfill()
            default: break
            }
        }
        connection.start(queue: .main)
        wait(for: [settled], timeout: 10)
        connection.cancel()
        XCTAssertFalse(connected, "\(ip):\(port) must not accept connections")
    }

    func testSettingOffGivesAClearError() {
        let off = HTTPAgentForwarder(port: 1, setup: { AgentSetup(enabled: false, key: "k") })
        let reply = forward(off, AgentCall(tool: "get_status"))
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.text, HTTPAgentForwarder.turnedOff)
        XCTAssertTrue(reply.text.contains("Settings → Remote → Allow AI agents"))
    }

    func testNotRunningGivesAClearError() {
        // Nothing listens on this port (a server that just stopped).
        let server = startServer { _ in AgentReply(ok: true, text: "hi") }
        let port = server.listeningPort ?? 1
        server.enabled = false
        let forwarder = HTTPAgentForwarder(port: port, setup: { AgentSetup(enabled: true, key: "key") })
        let reply = forward(forwarder, AgentCall(tool: "get_status"))
        XCTAssertFalse(reply.ok)
        XCTAssertEqual(reply.text, HTTPAgentForwarder.notReachable)
        XCTAssertTrue(reply.text.contains("Open StageView and turn on Settings → Remote → Allow AI agents"))

        let neverSetUp = HTTPAgentForwarder(port: port, setup: { AgentSetup(enabled: nil, key: nil) })
        XCTAssertEqual(forward(neverSetUp, AgentCall(tool: "get_status")).text, HTTPAgentForwarder.notReachable)
    }

    func testSetupComesFromStageViewsPreferences() {
        let domain = "StageViewTests.agent-prefs"
        UserDefaults(suiteName: domain)!.removePersistentDomain(forName: domain)
        XCTAssertEqual(AgentSetup.read(environment: [:], domains: [domain]), AgentSetup(enabled: nil, key: nil))
        let defaults = UserDefaults(suiteName: domain)!
        defaults.set(true, forKey: AgentLink.enabledKey)
        defaults.set("abc", forKey: AgentLink.keyKey)
        XCTAssertEqual(AgentSetup.read(environment: [:], domains: [domain]), AgentSetup(enabled: true, key: "abc"))
        XCTAssertEqual(AgentSetup.read(environment: [AgentLink.keyEnvironment: "env"], domains: [domain]).key, "env")
        defaults.removePersistentDomain(forName: domain)
    }
}

/// The real helper binary, run as MCP clients run it: a subprocess spoken to over stdin/stdout,
/// pointed at a StageView agent server (with a fake studio behind it) on a free loopback port.
final class HelperEndToEndTests: XCTestCase {
    var helperURL: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("stageview-mcp")
    }

    @MainActor
    func testInitializeListAndCallOverStdio() async throws {
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helperURL.path), "build the helper: \(helperURL.path)")
        let studio = FakeStudio()
        let runner = AgentToolRunner(studio: studio)
        let server = AgentServer(defaults: TestDefaults.fresh("agents-e2e"), port: 0) { await runner.run($0) }
        server.enabled = true
        defer { server.enabled = false }
        for _ in 0..<100 where server.listeningPort == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let port = try XCTUnwrap(server.listeningPort)

        let process = Process()
        process.executableURL = helperURL
        process.environment = [AgentLink.portEnvironment: String(port), AgentLink.keyEnvironment: server.key]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let lines = LineReader(output.fileHandleForReading)
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        func send(_ message: String) {
            input.fileHandleForWriting.write(Data((message + "\n").utf8))
        }
        func next() async throws -> JSONValue {
            for _ in 0..<400 {
                if let line = lines.pop() { return try JSONValue.decode(Data(line.utf8)) }
                try await Task.sleep(nanoseconds: 25_000_000)  // the server answers on this (main) thread meanwhile
            }
            XCTFail("the helper didn't answer")
            return .null
        }

        send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"e2e","version":"1"}}}"#)
        let initialized = try await next()
        XCTAssertEqual(initialized["id"], 1)
        XCTAssertEqual(initialized["result"]?["protocolVersion"], "2025-11-25")
        XCTAssertEqual(initialized["result"]?["serverInfo"]?["name"], "stageview")
        send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)

        send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let list = try await next()
        XCTAssertEqual(list["id"], 2, "the notification got no reply")
        XCTAssertEqual(list["result"]?["tools"]?.arrayValue?.count, AgentCatalog.tools.count)

        send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"go_live","arguments":{"background":"capitol"}}}"#)
        let called = try await next()
        XCTAssertEqual(called["id"], 3)
        XCTAssertEqual(called["result"]?["isError"], false)
        XCTAssertEqual(called["result"]?["content"]?.arrayValue?.first?["text"], "Capitol at Night is live on the backdrop.")
        XCTAssertEqual(called["result"]?["structuredContent"]?["mode"], "record")
        XCTAssertEqual(studio.calls, ["goLive(\(studio.backgroundList[0].id))"])

        send("this is not json")
        let parseError = try await next()
        XCTAssertEqual(parseError["error"]?["code"], -32700)

        // Closing stdin ends the helper.
        try input.fileHandleForWriting.close()
        for _ in 0..<100 where process.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationStatus, 0)
    }
}

/// Collects a pipe's output and hands it back line by line.
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []

    init(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            lock.withLock { self.take(data) }
        }
    }

    private func take(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...end)
        }
    }

    func pop() -> String? {
        lock.withLock { lines.isEmpty ? nil : lines.removeFirst() }
    }
}
