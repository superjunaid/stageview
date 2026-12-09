import AppKit
import CoreImage.CIFilterBuiltins
import Network

/// Tiny HTTP server so a phone on the same Wi-Fi can drive the show from a browser.
/// Every request must carry the access key (in the QR link), so other people on the
/// network can't take over the screen.
final class RemoteServer: ObservableObject {
    static let port: UInt16 = 8686

    @Published private(set) var token: String
    @Published private(set) var isReady = false
    @Published private(set) var status = "Starting…"
    /// When off, nothing listens on the network at all. Remembered between launches.
    @Published var enabled = RemoteServer.initialEnabled() {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            enabled ? start() : stop()
        }
    }

    private unowned let show: ShowController
    private var listener: NWListener?

    init(show: ShowController) {
        self.show = show
        if let saved = UserDefaults.standard.string(forKey: Self.tokenKey) {
            token = saved
        } else {
            token = Self.makeToken()
            UserDefaults.standard.set(token, forKey: Self.tokenKey)
        }
    }

    static let enabledKey = "remoteEnabled"
    static let tokenKey = "remoteToken"

    /// Off for a new install: the remote opens a port on the network, so it waits until it's
    /// switched on in Settings → Remote. An existing install keeps what it had: its stored
    /// choice, or on (the old default) when it never changed it. Every install that has run
    /// before has a remote key, which is made on first launch. Call before the key is made.
    static func initialEnabled(defaults: UserDefaults = .standard) -> Bool {
        if let stored = defaults.object(forKey: enabledKey) as? Bool { return stored }
        let existingInstall = defaults.string(forKey: tokenKey) != nil
        // Written down, so it doesn't depend on the key from now on.
        defaults.set(existingInstall, forKey: enabledKey)
        return existingInstall
    }

    /// Every action the remote and Stream Deck links understand. These names, their parameters,
    /// the key (k= or X-Token) and the port never change: Stream Deck keys depend on them.
    static let actions: Set<String> = [
        "go", "live", "next", "prev", "blackout", "text", "overlay", "record", "record-pause", "clear", "play", "restart",
        "prompter", "prompter-restart", "prompter-screen", "script-next", "script-prev", "faster", "slower",
        "best", "finish-all", "finish-approve", "slide-next", "slide-prev", "grid", "center-lines", "centering",
        "look", "look-off", "mirror", "prompter-clickthrough", "prompter-opacity", "overlays",
    ]

    private static func makeToken() -> String {
        // 12 characters from 31 (no look-alikes such as 0/o, 1/l/i): about 59 bits.
        String((0..<12).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! })
    }

    /// Replaces the access key: every phone link and Stream Deck key made with the old one stops working.
    func newKey() {
        token = Self.makeToken()
        UserDefaults.standard.set(token, forKey: Self.tokenKey)
    }

    /// Recomputed on read, since the Mac's IP changes when the network does.
    var url: URL? {
        guard isReady, let ip = Self.localIPv4() else { return nil }
        return URL(string: "http://\(ip):\(Self.port)/?k=\(token)")
    }

    func start() {
        guard enabled else {
            status = "The remote is off. Turn it on to control StageView from a phone or Stream Deck."
            return
        }
        guard listener == nil else { return }
        status = "Starting…"
        do {
            let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    isReady = true
                    status = Self.localIPv4() == nil ? "Not connected to a network." : "Ready"
                case .failed(let error):
                    isReady = false
                    status = "Couldn't start the remote on port \(Self.port): \(error.localizedDescription)"
                default:
                    break
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            status = "Couldn't start the remote: \(error.localizedDescription)"
        }
    }

    /// Stops listening; open phone pages lose their connection straight away.
    func stop() {
        listener?.cancel()
        listener = nil
        isReady = false
        status = "The remote is off. Turn it on to control StageView from a phone or Stream Deck."
    }

    func qrCode(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else {
            return nil
        }
        let rep = NSCIImageRep(ciImage: image)
        let result = NSImage(size: rep.size)
        result.addRepresentation(rep)
        return result
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = HTTPRequest(buffer) {
                let response = respond(to: request)
                connection.send(content: response.data, completion: .contentProcessed { _ in connection.cancel() })
            } else if done || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: HTTPRequest) -> HTTPResponse {
        let authorized = request.query["k"] == token || request.headers["x-token"] == token
        switch (request.method, request.path) {
        case ("GET", "/"):
            return authorized
                ? HTTPResponse(type: "text/html; charset=utf-8", body: Data(RemotePage.html.utf8))
                : .text(403, "Open the link from StageView (Show → Phone Remote & Stream Deck) to connect.")
        case _ where !authorized:
            return .text(403, "Forbidden")
        case ("GET", "/api/state"):
            return .json(state())
        case ("POST", "/api/command"):
            perform(request.body)
            return .json(state())
        case ("GET", "/api/command"):
            // For Stream Deck's Website action ("GET request in background").
            var fields: [String: Any] = request.query.filter { $0.key != "k" }
            if let visible = fields["visible"] as? String { fields["visible"] = visible == "true" || visible == "1" }
            if let body = try? JSONSerialization.data(withJSONObject: fields) { perform(body) }
            return .json(state())
        case ("GET", let path) where path.hasPrefix("/thumb/"):
            guard let id = UUID(uuidString: String(path.dropFirst("/thumb/".count))),
                  let jpeg = show.thumbnails[id].flatMap(Self.jpeg) else { return .text(404, "Not found") }
            return HTTPResponse(type: "image/jpeg", body: jpeg)
        default:
            return .text(404, "Not found")
        }
    }

    // MARK: API

    private struct Command: Decodable {
        let action: String
        let id: UUID?
        let title: String?
        let subtitle: String?
        let style: String?
        let visible: Bool?
        let target: String?
        /// A background by its name, for Stream Deck keys ("live" with name=Capitol), or a web
        /// overlay's ("overlay" with name=VOCA).
        let name: String?
        /// on, off or toggle (mirror, prompter-clickthrough, record-pause, overlay, overlays).
        let state: String?
        /// 0-100 (prompter-opacity; its target is screen, and floating is ignored). A number from the phone page, text from a Stream Deck link.
        let value: FlexibleString?
    }

    /// Decodes a JSON string or number as text.
    struct FlexibleString: Decodable {
        let text: String

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                text = String(number)
            } else {
                text = try container.decode(String.self)
            }
        }
    }

    private struct State: Encodable {
        struct Item: Encodable {
            let id: UUID
            let name: String
            let kind: String
        }
        struct Overlay: Encodable {
            let title: String
            let subtitle: String
            let style: String
            let visible: Bool
            let target: String
        }
        let items: [Item]
        let live: UUID?
        let isVideo: Bool
        let isPlaying: Bool
        let blackout: Bool
        let recording: Bool
        /// The recording is paused (Pause Recording).
        let paused: Bool
        let script: Script?
        let batch: String?
        let deck: Deck?
        struct Deck: Encodable {
            let title: String
            let slide: Int
            let count: Int
        }
        struct Script: Encodable {
            let title: String
            let cursor: Int
            let words: Int
            let running: Bool
        }
        /// The lower third (its action is `overlay` without a name).
        let overlay: Overlay
        /// The web overlays: the all-overlays switch and each overlay.
        let webOverlays: WebOverlays
        struct WebOverlays: Encodable {
            let on: Bool
            let items: [WebOverlayItem]
        }
        struct WebOverlayItem: Encodable {
            let name: String
            let enabled: Bool
            /// On, loaded and the all-overlays switch on.
            let showing: Bool
            let target: String
            let opacity: Int
            /// off, loading, live or failed.
            let status: String
            let message: String?
        }
        /// Whether the prompter screen mirrors the main screen.
        let mirrored: Bool
        let clickThrough: Bool
        /// The prompter screen's dimming, 0-100 (100 is solid black).
        let prompterScreenOpacity: Int
        /// Why the last command didn't happen, in plain words (e.g. mirroring while recording).
        let message: String?
    }

    /// Set by a command that was refused; sent with the next state, then cleared.
    private var message: String?

    private func perform(_ body: Data) {
        guard let command = try? JSONDecoder().decode(Command.self, from: body) else { return }
        guard Self.actions.contains(command.action) else {
            // prompter-window (the floating prompter, never released) and anything else unknown.
            message = "StageView doesn't know the action \(command.action)."
            return
        }
        // prompter-clickthrough and prompter-opacity.
        if let prompter = SeeThroughLogic.command(action: command.action, state: command.state,
                                                  value: command.value?.text, target: command.target) {
            message = show.perform(prompter)
            return
        }
        // Web overlays: overlay with a name, and overlays. (overlay without a name is the lower third.)
        if let overlays = WebOverlayCommand.parse(action: command.action, name: command.name, state: command.state) {
            message = show.webOverlays.apply(overlays)
            return
        }
        // blackout and clear: the backdrop's two live switches.
        if let backdrop = BackdropControl.remoteAction(command.action) {
            show.perform(backdrop)
            return
        }
        switch command.action {
        case "live":
            let match = command.id.flatMap(show.item(id:))
                ?? command.name.flatMap { name in
                    // The name shown in StageView, or the file's own name (older Stream Deck links).
                    show.items.first { show.displayName($0).localizedCaseInsensitiveCompare(name) == .orderedSame }
                        ?? show.items.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
                }
            if let item = match {
                show.selection = item.id
                show.goLive(item)
            }
        case "go": show.goLiveSelected()
        case "prompter": show.scripts?.toggle()
        case "best": show.scripts?.markLastTakeBest()
        case "finish-all": show.scripts?.startBatch()
        case "finish-approve": show.scripts?.approveBatch()
        case "prompter-restart": show.scripts?.restart()
        case "script-next": show.scripts?.step(1)
        case "script-prev": show.scripts?.step(-1)
        case "faster": if let scripts = show.scripts { scripts.speed = min(2, scripts.speed + 0.1) }
        case "slower": if let scripts = show.scripts { scripts.speed = max(0.5, scripts.speed - 0.1) }
        case "prompter-screen": show.prompterOn.toggle()
        case "slide-next": show.stepSlide(1)
        case "slide-prev": show.stepSlide(-1)
        case "text": show.overlayVisible.toggle()
        case "next": show.step(1)
        case "prev": show.step(-1)
        case "play": show.togglePlay()
        case "restart": show.restart()
        case "record": show.camera?.toggleRecording()
        case "record-pause":
            // Pause or resume the recording: state=on (pause), off (resume) or toggle (default).
            if let camera = show.camera {
                if camera.isRecording {
                    camera.pauseRequest(PauseRequest(state: command.state))
                } else {
                    message = "Nothing is recording, so there's nothing to pause."
                }
            }
        case "grid": if let framing = show.camera?.framing { framing.showGrid.toggle() }
        case "center-lines": if let framing = show.camera?.framing { framing.showCenter.toggle() }
        case "centering": if let framing = show.camera?.framing { framing.centeringHint.toggle() }
        case "look":
            // A software look preset by name (look with name=Broadcast); turns the look on.
            if let look = show.camera?.pictureLook, let preset = command.name.flatMap(LookPreset.named) {
                look.choose(preset)
                look.enabled = true
            }
        case "look-off": show.camera?.pictureLook.enabled = false
        case "prompter-opacity": message = "prompter-opacity needs value=0-100."
        case "mirror":
            // Mirror the main screen onto the prompter screen: state=on, off or toggle (default).
            let request = command.state.flatMap { MirrorRequest(rawValue: $0.lowercased()) } ?? .toggle
            message = show.requestMirror(request, fromRemote: true)
        case "overlay":
            if let title = command.title { show.overlayTitle = title }
            if let subtitle = command.subtitle { show.overlaySubtitle = subtitle }
            if let style = command.style.flatMap(OverlayStyle.init(rawValue:)) { show.overlayStyle = style }
            if let visible = command.visible { show.overlayVisible = visible }
            if let target = command.target.flatMap(OverlayTarget.init(rawValue:)) { show.overlayTarget = target }
        default:
            break
        }
    }

    private func state() -> Data {
        let state = State(
            items: show.items.map { .init(id: $0.id, name: show.displayName($0), kind: $0.kind.rawValue) },
            live: show.live?.id,
            isVideo: show.live?.kind == .video,
            isPlaying: show.isPlaying,
            blackout: show.blackout,
            recording: show.camera?.isRecording ?? false,
            paused: show.camera?.isPaused ?? false,
            script: show.scripts?.script.map { script in
                .init(title: script.title, cursor: show.scripts?.cursor ?? 0,
                      words: script.spoken.count, running: show.scripts?.running ?? false)
            },
            batch: show.scripts?.batch.map { String(describing: $0) },
            deck: show.presentation.map { .init(title: $0.title, slide: show.slide + 1, count: $0.count) },
            overlay: .init(title: show.overlayTitle, subtitle: show.overlaySubtitle,
                           style: show.overlayStyle.rawValue, visible: show.overlayVisible,
                           target: show.overlayTarget.rawValue),
            webOverlays: .init(on: show.webOverlays.allOn, items: show.webOverlays.overlays.map { overlay in
                let status = show.webOverlays.status(of: overlay)
                return .init(name: overlay.name, enabled: overlay.enabled,
                             showing: show.webOverlays.allOn && status == .live, target: overlay.target.rawValue,
                             opacity: overlay.opacity, status: Self.statusName(status),
                             message: { if case .failed(let reason) = status { reason } else { nil } }())
            }),
            mirrored: show.mirror.isMirrored,
            clickThrough: show.seeThrough.clickThrough,
            prompterScreenOpacity: show.seeThrough.dimmingPercent,
            message: message)
        message = nil
        return (try? JSONEncoder().encode(state)) ?? Data("{}".utf8)
    }

    // MARK: Helpers

    static func statusName(_ status: WebOverlayStatus) -> String {
        switch status {
        case .off: return "off"
        case .loading: return "loading"
        case .live: return "live"
        case .failed: return "failed"
        }
    }

    private static func jpeg(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// The Mac's Wi-Fi/Ethernet IPv4 address, preferring en* interfaces over VPN tunnels.
    static func localIPv4() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        var candidates: [(interface: String, ip: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            candidates.append((String(cString: entry.ifa_name), ip))
        }
        return (candidates.first { $0.interface.hasPrefix("en") } ?? candidates.first)?.ip
    }
}

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    /// Returns nil until the buffer holds the full headers and body.
    init?(_ data: Data) {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        guard data.endIndex - headerEnd.upperBound >= length else { return nil }

        let components = URLComponents(string: String(requestLine[1]))
        method = String(requestLine[0])
        path = components?.path ?? "/"
        query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                           uniquingKeysWith: { first, _ in first })
        self.headers = headers
        body = Data(data[headerEnd.upperBound..<headerEnd.upperBound + length])
    }
}

struct HTTPResponse {
    var status = 200
    let type: String
    let body: Data

    static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, type: "text/plain; charset=utf-8", body: Data(message.utf8))
    }

    static func json(_ body: Data) -> HTTPResponse {
        HTTPResponse(type: "application/json", body: body)
    }

    var data: Data {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large"][status] ?? "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(type)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
