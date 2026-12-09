import Foundation
import Network
import StageViewAgent

/// Takes tool calls from AI agents (through the stageview-mcp helper) on this Mac only:
/// listens on 127.0.0.1, never on the network, and only while Settings → Remote → Allow AI
/// agents (MCP) is on. Separate from the phone remote, which can stay off. Every call carries
/// the agent key from StageView's preferences, which only this user's processes can read.
final class AgentServer: ObservableObject {
    typealias Handler = @MainActor (AgentCall) async -> AgentReply

    /// Off for everyone until switched on. Remembered between launches.
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: AgentLink.enabledKey)
            enabled ? start() : stop()
        }
    }
    @Published private(set) var status = ""
    /// The port actually listened on, once listening.
    @Published private(set) var listeningPort: UInt16?
    private(set) var key: String

    let port: UInt16
    private let defaults: UserDefaults
    private let handler: Handler
    private var listener: NWListener?

    init(defaults: UserDefaults = .standard, port: UInt16 = AgentLink.defaultPort, handler: @escaping Handler) {
        self.defaults = defaults
        self.port = port
        self.handler = handler
        enabled = defaults.bool(forKey: AgentLink.enabledKey)
        if let saved = defaults.string(forKey: AgentLink.keyKey), saved.count >= 32 {
            key = saved
        } else {
            key = AgentLink.makeKey()
            defaults.set(key, forKey: AgentLink.keyKey)
        }
        status = Self.offStatus
    }

    static let offStatus = "Off. AI agents can't control StageView."

    /// Listening parameters: TCP on 127.0.0.1 only, so nothing on the network can connect.
    static func parameters(port: UInt16) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    func start() {
        guard enabled else {
            status = Self.offStatus
            return
        }
        guard listener == nil else { return }
        status = "Starting…"
        do {
            let listener = try NWListener(using: Self.parameters(port: port))
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    listeningPort = listener?.port?.rawValue
                    status = "On. Agents on this Mac can control StageView."
                case .failed(let error):
                    listeningPort = nil
                    status = "Couldn't listen for agents on port \(port): \(error.localizedDescription)"
                    self.listener?.cancel()
                    self.listener = nil
                default:
                    break
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            status = "Couldn't listen for agents: \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        listeningPort = nil
        status = Self.offStatus
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        // Belt and braces: the listener only takes loopback connections already.
        guard Self.isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: .main)
        receive(on: connection, buffer: Data())
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || address == IPv6Address("::ffff:127.0.0.1")
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > Self.maxRequest {
                send(.text(413, "Too large"), on: connection)
            } else if let request = HTTPRequest(buffer) {
                switch Self.check(request, key: key) {
                case .reject(let response):
                    send(response, on: connection)
                case .call(let call):
                    let handler = handler
                    Task { @MainActor [weak self] in
                        let reply = await handler(call)
                        self?.send(.json((try? JSONEncoder().encode(reply)) ?? Data("{}".utf8)), on: connection)
                    }
                }
            } else if done || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, buffer: buffer)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.data, completion: .contentProcessed { _ in connection.cancel() })
    }

    static let maxRequest = 1_000_000

    enum Decision {
        case reject(HTTPResponse)
        case call(AgentCall)
    }

    /// Only POST /mcp/call with the agent key, from a program rather than a web page.
    static func check(_ request: HTTPRequest, key: String) -> Decision {
        // Browsers send Origin on cross-site POSTs; agents' helper never does.
        if request.headers["origin"] != nil { return .reject(.text(403, "Forbidden")) }
        guard AgentLink.keysMatch(request.headers[AgentLink.keyHeader.lowercased()], key) else {
            return .reject(.text(403, "Forbidden"))
        }
        guard request.path == AgentLink.path else { return .reject(.text(404, "Not found")) }
        guard request.method == "POST" else { return .reject(.text(405, "Use POST")) }
        guard let call = try? JSONDecoder().decode(AgentCall.self, from: request.body) else {
            return .reject(.text(400, "Expected {\"tool\": ..., \"arguments\": {...}}"))
        }
        return .call(call)
    }
}
