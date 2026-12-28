import Combine
import Foundation
import Network

/// An ATEM switcher on the network: what's live, whether it's recording or streaming, and
/// switching cameras. Off until turned on in Settings → Camera. It works next to ATEM Software
/// Control, and doesn't need it.
final class AtemSwitcher: ObservableObject {
    enum Phase: Equatable { case off, needsAddress, connecting, connected, noAnswer }

    enum Style: String, CaseIterable, Identifiable {
        case transition, cut
        var id: String { rawValue }
        var label: String { self == .transition ? "The ATEM's transition" : "A cut" }
    }

    @Published private(set) var phase = Phase.off
    @Published private(set) var state = AtemState()
    /// A Canon mustn't be connected or let go now: the switcher is recording or streaming, was
    /// when it last answered, or hasn't had a chance to say yet.
    @Published private(set) var holdsCameras = false
    @Published var showingPanel = false
    /// The address being typed; used once `connect` is pressed.
    @Published var draftAddress: String
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: "atemControl")
            restart()
        }
    }
    /// StageView's Record button records on the ATEM too, with the same file name.
    @Published var recordsTogether: Bool { didSet { defaults.set(recordsTogether, forKey: "atemRecordsTogether") } }
    @Published private(set) var recording = AtemRecording()
    @Published var style: Style { didSet { defaults.set(style.rawValue, forKey: "atemSwitchStyle") } }

    private(set) var address: String
    private let defaults: UserDefaults
    private var link: AtemLink?
    private var connection: NWConnection?
    private var timer: Timer?
    /// The first moments after starting, when what the ATEM is doing isn't known.
    private var settling = false
    private var attempt = 0
    /// Read while the first full status is arriving, then shown in one go.
    private var incoming = AtemState()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "atemControl")
        style = Style(rawValue: defaults.string(forKey: "atemSwitchStyle") ?? "") ?? .transition
        recordsTogether = defaults.bool(forKey: "atemRecordsTogether")
        address = defaults.string(forKey: "atemAddress") ?? ""
        draftAddress = address
    }

    func start() { if enabled { restart() } }

    /// Uses the typed address.
    func connect() {
        address = draftAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        draftAddress = address
        defaults.set(address, forKey: "atemAddress")
        restart()
    }

    var liveName: String? { state.name(state.program) }
    var canSwitch: Bool { phase == .connected && !state.inTransition }

    func switchTo(_ input: AtemState.Input) {
        guard canSwitch, input.switchable, state.program != input.id else { return }
        send(Self.commands(to: input.id, style: style))
    }

    static func commands(to input: UInt16, style: Style) -> [AtemBlock] {
        style == .cut ? [.program(input)] : [.preview(input), .auto]
    }

    // MARK: Recording together

    var together: Bool { enabled && recordsTogether }

    /// StageView is starting to record to a file with this name.
    func recordingBegan(name: String) {
        guard together else { return }
        update { $0.begin(name: name, state: state, connected: phase == .connected, now: now) }
    }

    func recordingEnded() {
        update { $0.end(connected: phase == .connected, now: now) }
    }

    private func update(_ change: (inout AtemRecording) -> [AtemBlock]) {
        var next = recording
        let commands = change(&next)
        if next != recording { recording = next }
        send(commands)
    }

    private func followRecording() {
        guard recording.phase != .idle else { return }
        update { $0.follow(state, connected: phase == .connected, now: now) }
    }

    static func holds(enabled: Bool, settling: Bool, onAir: Bool) -> Bool { enabled && (settling || onAir) }

    // MARK: Connection

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func restart() {
        close()
        attempt += 1
        state = AtemState()
        recording = AtemRecording()
        settling = false
        guard enabled else {
            phase = .off
            showingPanel = false
            return updateHold()
        }
        guard !address.isEmpty else {
            phase = .needsAddress
            return updateHold()
        }
        phase = .connecting
        settling = true
        updateHold()
        let current = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + AtemLink.silence + 1) { [weak self] in
            guard let self, self.attempt == current, self.settling else { return }
            self.settling = false
            self.updateHold()
        }
        open()
    }

    private func open() {
        close()
        guard let port = NWEndpoint.Port(rawValue: 9910) else { return }
        incoming = AtemState()
        link = AtemLink(now: now)
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: .udp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connection === self.connection, state == .ready else { return }
            connection.send(content: AtemLink.hello, completion: .idempotent)
        }
        listen(connection)
        connection.start(queue: .main)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        // Also while a menu is open, or StageView is finishing a recording before it quits.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func close() {
        timer?.invalidate()
        timer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        link = nil
    }

    private func listen(_ connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, connection === self.connection else { return }
            if let data { self.received(data) }
            // After an error the timer notices the silence and starts again.
            if error == nil, connection === self.connection { self.listen(connection) }
        }
    }

    private func received(_ data: Data) {
        guard let reply = link?.receive(data, now: now) else { return }
        reply.send.forEach(transmit)
        guard !reply.blocks.isEmpty else { return }
        reply.blocks.forEach { incoming.read($0) }
        guard incoming.complete else { return }
        if phase != .connected { phase = .connected }
        if incoming != state { state = incoming }
        followRecording()
        settling = false
        updateHold()
    }

    private func tick() {
        link?.tick(now: now).forEach(transmit)
        followRecording()
        guard link?.phase == .lost else { return }
        // Keeps trying. The last status stays for `holdsCameras`, but isn't shown as current.
        if phase != .noAnswer { phase = .noAnswer }
        open()
    }

    private func send(_ commands: [AtemBlock]) {
        if let packet = link?.send(commands, now: now) { transmit(packet) }
    }

    private func transmit(_ packet: Data) {
        connection?.send(content: packet, completion: .idempotent)
    }

    private func updateHold() {
        let hold = Self.holds(enabled: enabled, settling: settling, onAir: state.onAir)
        if hold != holdsCameras { holdsCameras = hold }
    }
}
