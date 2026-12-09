import Foundation

/// What the helper knows about StageView's agent setting, read from StageView's preferences.
public struct AgentSetup: Equatable, Sendable {
    public var enabled: Bool?
    public var key: String?

    public init(enabled: Bool?, key: String?) {
        self.enabled = enabled
        self.key = key
    }

    /// StageView's preferences, as the same user: the first domain where agents are on, else the
    /// first with a key. Environment overrides come first (tests, development).
    public static func read(environment: [String: String] = ProcessInfo.processInfo.environment,
                            domains: [String] = AgentLink.preferenceDomains) -> AgentSetup {
        if let key = environment[AgentLink.keyEnvironment], !key.isEmpty { return AgentSetup(enabled: true, key: key) }
        var found: [AgentSetup] = []
        for domain in domains {
            CFPreferencesAppSynchronize(domain as CFString)
            let enabled = CFPreferencesCopyAppValue(AgentLink.enabledKey as CFString, domain as CFString) as? Bool
            let key = CFPreferencesCopyAppValue(AgentLink.keyKey as CFString, domain as CFString) as? String
            found.append(AgentSetup(enabled: enabled, key: key))
        }
        return found.first { $0.enabled == true && $0.key != nil }
            ?? found.first { $0.key != nil }
            ?? found.first { $0.enabled != nil }
            ?? AgentSetup(enabled: nil, key: nil)
    }
}

/// Sends each tool call to StageView over 127.0.0.1 and turns every way that can fail into
/// words an agent can pass on.
public final class HTTPAgentForwarder: AgentForwarding {
    public let port: UInt16
    private let setup: () -> AgentSetup
    /// Opens StageView when it isn't running (only with --launch); returns whether it tried.
    private let launch: (() -> Bool)?
    private let timeout: TimeInterval
    private let session: URLSession

    public init(port: UInt16, setup: @escaping () -> AgentSetup, launch: (() -> Bool)? = nil, timeout: TimeInterval = 90) {
        self.port = port
        self.setup = setup
        self.launch = launch
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]  // straight to 127.0.0.1, never through a proxy
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    public static let notReachable = "StageView isn't reachable. " + AgentLink.setupHint
    public static let turnedOff = "AI agents are turned off in StageView. Turn on Settings → Remote → Allow AI agents (MCP)."

    public func call(_ call: AgentCall) -> AgentReply {
        let current = setup()
        if current.enabled == false { return .failure(Self.turnedOff) }
        guard let key = current.key else { return .failure(Self.notReachable) }
        switch send(call, key: key) {
        case .reply(let reply):
            return reply
        case .refused:
            guard let launch, launch() else { return .failure(Self.notReachable) }
            // Give StageView time to open and start listening.
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                let key = setup().key ?? key
                if case .reply(let reply) = send(call, key: key) { return reply }
            }
            return .failure("StageView was opened but didn't answer in time. " + AgentLink.setupHint)
        case .failed(let message):
            return .failure(message)
        }
    }

    enum Outcome {
        case reply(AgentReply)
        case refused
        case failed(String)
    }

    func send(_ call: AgentCall, key: String) -> Outcome {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(AgentLink.path)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: AgentLink.keyHeader)
        request.httpBody = try? JSONEncoder().encode(call)
        request.timeoutInterval = timeout

        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        session.dataTask(with: request) { data, response, error in
            box.set(data, response as? HTTPURLResponse, error)
            done.signal()
        }.resume()
        done.wait()
        let (data, response, error) = box.get()

        if let error = error as? URLError {
            switch error.code {
            case .cannotConnectToHost, .networkConnectionLost, .cannotFindHost, .notConnectedToInternet:
                return .refused
            case .timedOut:
                return .failed("StageView didn't answer in time. It may be busy; check it and try again.")
            default:
                return .failed("Couldn't reach StageView: \(error.localizedDescription)")
            }
        } else if let error {
            return .failed("Couldn't reach StageView: \(error.localizedDescription)")
        }
        guard let response, let data else { return .failed("StageView sent an empty answer.") }
        switch response.statusCode {
        case 200:
            guard let reply = try? JSONDecoder().decode(AgentReply.self, from: data) else {
                return .failed("StageView's answer couldn't be read. Is StageView up to date?")
            }
            return .reply(reply)
        case 403:
            return .failed("StageView didn't accept the agent key. Turn Settings → Remote → Allow AI agents (MCP) off and on, then try again.")
        case 404:
            return .failed("This StageView doesn't take agent calls. Update StageView, then " + AgentLink.setupHint)
        default:
            return .failed("StageView answered with an error (\(response.statusCode)): \(String(decoding: data, as: UTF8.self))")
        }
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (Data?, HTTPURLResponse?, Error?) = (nil, nil, nil)

    func set(_ data: Data?, _ response: HTTPURLResponse?, _ error: Error?) {
        lock.withLock { value = (data, response, error) }
    }

    func get() -> (Data?, HTTPURLResponse?, Error?) { lock.withLock { value } }
}
