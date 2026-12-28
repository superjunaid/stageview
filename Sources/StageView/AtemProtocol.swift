import Foundation

// What a Blackmagic ATEM switcher says over the network, as plain values: the packets, the parts
// of its status StageView shows, and the conversation that keeps the connection reliable. No
// networking here (AtemSwitcher.swift has that), so all of it is tested without a switcher.
//
// The protocol isn't published by Blackmagic. This follows how the open-source
// sofie-atem-connection (MIT) describes it, checked against an ATEM Mini Extreme ISO.

/// One named message: a status the switcher sends, or a command to it.
struct AtemBlock: Equatable {
    let name: String
    let payload: Data

    static func preview(_ input: UInt16) -> AtemBlock { AtemBlock(name: "CPvI", payload: source(input)) }
    static func program(_ input: UInt16) -> AtemBlock { AtemBlock(name: "CPgI", payload: source(input)) }
    static let auto = AtemBlock(name: "DAut", payload: Data(count: 4))

    private static func source(_ input: UInt16) -> Data {
        Data([0, 0, UInt8(input >> 8), UInt8(input & 0xFF)])
    }

    var encoded: Data {
        var data = Data()
        data.append(be: UInt16(8 + payload.count))
        data.append(be: UInt16(0))
        data.append(contentsOf: name.utf8)
        data.append(payload)
        return data
    }

    /// The blocks in a packet's body. Stops at the first one that doesn't add up.
    static func read(_ body: Data) -> [AtemBlock] {
        var blocks: [AtemBlock] = [], at = 0
        while let length = body.be16(at).map(Int.init), length >= 8, length <= body.count - at {
            let start = body.startIndex + at
            // Latin-1, so every four bytes are a name.
            let name = String(body[(start + 4)..<(start + 8)].map { Character(UnicodeScalar($0)) })
            // Never kept, not even for a moment: the streaming service's key and login.
            if name != "SRSU" && name != "SAth" {
                blocks.append(AtemBlock(name: name, payload: Data(body[(start + 8)..<(start + length)])))
            }
            at += length
        }
        return blocks
    }
}

extension Data {
    mutating func append(be value: UInt16) { append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)]) }

    func be16(_ at: Int) -> UInt16? {
        guard at >= 0, at + 2 <= count else { return nil }
        return UInt16(self[startIndex + at]) << 8 | UInt16(self[startIndex + at + 1])
    }

    func byte(_ at: Int) -> UInt8? { at >= 0 && at < count ? self[startIndex + at] : nil }

    /// Text in a fixed-width field, up to the first zero (leftovers can follow it).
    fileprivate func text(_ at: Int, _ width: Int) -> String {
        guard at < count else { return "" }
        let field = self[(startIndex + at)..<(startIndex + Swift.min(count, at + width))]
        return String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// The parts of the switcher's status StageView shows, for its first (on most, only) program.
struct AtemState: Equatable {
    struct Input: Equatable, Identifiable {
        let id: UInt16
        let name: String
        let shortName: String
        /// Can be put on air from StageView: the cameras, and SuperSource.
        let switchable: Bool
    }

    var model = ""
    var inputs: [Input] = []
    var program: UInt16?
    var preview: UInt16?
    var inTransition = false
    var recording = false
    var streaming = false
    /// What the ATEM names its recordings.
    var recordingName: String?
    /// Why it can't record now, or nil. Models without recording never report any status.
    var recordProblem: String? = "this ATEM doesn't record"
    /// The first full status has arrived.
    var complete = false

    /// Something would be spoilt by a picture going dark.
    var onAir: Bool { recording || streaming }
    var switchable: [Input] { inputs.filter(\.switchable) }

    func name(_ id: UInt16?) -> String? {
        guard let id else { return nil }
        return inputs.first { $0.id == id }?.name ?? "Input \(id)"
    }

    mutating func read(_ block: AtemBlock) {
        let data = block.payload
        switch block.name {
        case "_pin": model = data.text(0, 44)
        case "InPr":
            guard let id = data.be16(0), let kind = data.byte(32) else { return }
            let name = data.text(2, 20), short = data.text(22, 4)
            // 0 is a camera input, 6 SuperSource.
            let input = Input(id: id, name: name.isEmpty ? "Input \(id)" : name, shortName: short, switchable: kind == 0 || kind == 6)
            if let index = inputs.firstIndex(where: { $0.id == id }) { inputs[index] = input } else { inputs.append(input) }
        case "PrgI" where data.byte(0) == 0: program = data.be16(2) ?? program
        case "PrvI" where data.byte(0) == 0: preview = data.be16(2) ?? preview
        case "TrPs" where data.byte(0) == 0: inTransition = data.byte(1) == 1
        case "RTMS":
            // Bit 0 recording, bit 7 stopping (the file isn't closed yet).
            guard let bits = data.be16(0) else { return }
            recording = bits & 0x81 != 0
            if bits & 0x04 != 0 {
                recordProblem = "the ATEM's drive is full"
            } else if bits & 0x08 != 0 {
                recordProblem = "the ATEM's drive has a problem"
            } else if bits & 0x10 != 0 {
                recordProblem = "the ATEM's drive isn't formatted for it"
            } else {
                recordProblem = bits == 0 ? "the ATEM has no drive to record on" : nil
            }
        case "RMSu": recordingName = data.text(0, 128)
        case "StRS":
            // Bit 1 connecting, 2 streaming, 5 stopping.
            if let bits = data.be16(0) { streaming = bits & 0x26 != 0 }
        case "InCm": complete = true
        default: break
        }
    }
}

/// The conversation with a switcher: hello, a receipt for everything it sends, and commands sent
/// again until it has them. Takes packets and the time, and gives back packets to send.
struct AtemLink {
    enum Phase { case greeting, connected, lost }

    struct Reply {
        var send: [Data] = []
        var blocks: [AtemBlock] = []
    }

    static let hello = Data([0x10, 0x14, 0x53, 0xAB, 0, 0, 0, 0, 0, 0x3A, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
    static let silence: TimeInterval = 5
    static let resendAfter: TimeInterval = 0.1
    static let resends = 10
    private static let wrap = 1 << 15

    private(set) var phase = Phase.greeting
    private var session: UInt16 = 0
    private var received = 0
    private var nextID = 1
    private var heard: TimeInterval
    /// When a packet first arrived ahead of one that's missing.
    private var gapSince: TimeInterval?
    private var waiting: [(id: Int, packet: Data, sent: TimeInterval, tries: Int)] = []

    init(now: TimeInterval) { heard = now }

    mutating func receive(_ packet: Data, now: TimeInterval) -> Reply {
        guard phase != .lost, let head = packet.be16(0), Int(head & 0x7FF) == packet.count, packet.count >= 12,
              let session = packet.be16(2), let acked = packet.be16(4), let id = packet.be16(10).map(Int.init) else { return Reply() }
        let flags = head >> 11
        heard = now
        var reply = Reply()
        if flags & 0x02 != 0 {
            // Its answer to hello: 2 is yes, anything else is no (too many connections).
            guard phase == .greeting, packet.byte(12) == 2 else {
                if phase == .greeting { phase = .lost }
                return reply
            }
            phase = .connected
            self.session = session
            received = id
            reply.send.append(receipt())
            return reply
        }
        guard phase == .connected else { return reply }
        self.session = session
        if flags & 0x01 != 0, id < Self.wrap {
            let ahead = (id - received + Self.wrap) % Self.wrap
            if ahead == 1 {
                received = id
                gapSince = nil
                reply.blocks = AtemBlock.read(Data(packet.dropFirst(12)))
                reply.send.append(receipt())
            } else if ahead == 0 || ahead > Self.wrap / 2 {
                reply.send.append(receipt())  // had it already; the receipt was lost
            } else {
                gapSince = gapSince ?? now  // without a receipt, the missing one comes again
            }
        }
        if flags & 0x10 != 0 {
            waiting.removeAll { (Int(acked) - $0.id + Self.wrap) % Self.wrap < Self.wrap / 2 }
        }
        return reply
    }

    /// Commands go in one packet, so they arrive together and in order.
    mutating func send(_ commands: [AtemBlock], now: TimeInterval) -> Data? {
        guard phase == .connected, !commands.isEmpty else { return nil }
        let body = commands.reduce(into: Data()) { $0.append($1.encoded) }
        let packet = header(flags: 0x01, length: 12 + body.count, id: UInt16(nextID)) + body
        waiting.append((nextID, packet, now, 0))
        nextID = (nextID + 1) % Self.wrap
        return packet
    }

    /// Call often: gives what needs sending again, and notices when the switcher has gone.
    mutating func tick(now: TimeInterval) -> [Data] {
        guard phase != .lost else { return [] }
        if now - heard > Self.silence || gapSince.map({ now - $0 > Self.silence }) == true || waiting.contains(where: { $0.tries >= Self.resends }) {
            phase = .lost
            waiting = []
            return []
        }
        var again: [Data] = []
        for index in waiting.indices where now - waiting[index].sent >= Self.resendAfter {
            waiting[index].sent = now
            waiting[index].tries += 1
            again.append(waiting[index].packet)  // the same number, so it's only acted on once
        }
        return again
    }

    private func receipt() -> Data { header(flags: 0x10, length: 12, acked: UInt16(received)) }

    private func header(flags: UInt16, length: Int, acked: UInt16 = 0, id: UInt16 = 0) -> Data {
        var data = Data()
        data.append(be: flags << 11 | UInt16(length))
        data.append(be: session)
        data.append(be: acked)
        data.append(be: UInt16(0))
        data.append(be: UInt16(0))
        data.append(be: id)
        return data
    }
}
