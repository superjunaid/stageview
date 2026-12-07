import Foundation
@testable import StageView

/// Answers every request made through `MockHTTP.session` with the current handler, and
/// records what was asked. No real network.
final class MockHTTP: URLProtocol {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()

        static func json(_ object: Any, status: Int = 200) -> Reply {
            Reply(status: status, headers: ["Content-Type": "application/json"],
                  body: try! JSONSerialization.data(withJSONObject: object))
        }
    }

    struct Seen {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data

        var path: String { url.path }
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
        var form: [String: String] {
            Dictionary(uniqueKeysWithValues: String(decoding: body, as: UTF8.self).split(separator: "&").map { pair in
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                return (parts[0], parts.count > 1 ? parts[1] : "")
            })
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((Seen) throws -> Reply)?
    nonisolated(unsafe) private static var seen: [Seen] = []
    nonisolated(unsafe) private static var inFlight = 0
    nonisolated(unsafe) private(set) static var maxInFlight = 0
    /// Seconds each request takes, so parallel requests overlap.
    nonisolated(unsafe) static var delay: TimeInterval = 0

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTP.self]
        return URLSession(configuration: config)
    }

    static func reset(_ handler: @escaping (Seen) throws -> Reply) {
        lock.withLock {
            self.handler = handler
            seen = []
            inFlight = 0
            maxInFlight = 0
            delay = 0
        }
    }

    static var requests: [Seen] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let seen = Seen(method: request.httpMethod ?? "GET", url: request.url!,
                        headers: request.allHTTPHeaderFields ?? [:], body: body)
        let (handler, delay) = Self.lock.withLock { () -> (((Seen) throws -> Reply)?, TimeInterval) in
            Self.seen.append(seen)
            Self.inFlight += 1
            Self.maxInFlight = max(Self.maxInFlight, Self.inFlight)
            return (Self.handler, Self.delay)
        }
        let finish = { [self] in
            Self.lock.withLock { Self.inFlight -= 1 }
            do {
                guard let handler else { throw URLError(.notConnectedToInternet) }
                let reply = try handler(seen)
                let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                               headerFields: reply.headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: reply.body)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: finish)
        } else {
            finish()
        }
    }

    override func stopLoading() {}
}

/// A fixed token, counting how often it was asked to refresh.
final class FixedTokens: PodGlueTokenProvider {
    var token = "access-1"
    var refreshes = 0
    func accessToken(forceRefresh: Bool) async throws -> String {
        if forceRefresh {
            refreshes += 1
            token = "access-\(refreshes + 1)"
        }
        return token
    }
    var ended = false
    func signInEnded() async { ended = true }
}

let testConfig = PodGlueConfig(baseURL: URL(string: "https://api.example.test")!, clientID: "stageview-test")
let apiPrefix = "/functions/v1/api-v1/v1"

/// A JWT with the given payload (unsigned; StageView only reads it for display).
func fakeJWT(_ payload: [String: Any]) -> String {
    let body = PKCE.base64URL(try! JSONSerialization.data(withJSONObject: payload))
    return "eyJhbGciOiJIUzI1NiJ9.\(body).sig"
}
