import XCTest
@testable import StageView

/// The switcher's side: numbers its packets, remembers what it was told, and acts on a numbered
/// command once.
private struct FakeAtem {
    var session: UInt16 = 0x8001
    var nextID: UInt16 = 1
    var acked: UInt16 = 0
    var done: [AtemBlock] = []
    private var last: UInt16 = 0

    static func packet(_ flags: UInt16, session: UInt16, acked: UInt16 = 0, id: UInt16 = 0, _ body: Data = Data()) -> Data {
        var data = Data()
        data.append(be: flags << 11 | UInt16(12 + body.count))
        data.append(be: session); data.append(be: acked); data.append(be: UInt16(0)); data.append(be: UInt16(0)); data.append(be: id)
        return data + body
    }

    func welcome(_ answer: UInt8 = 2) -> Data { Self.packet(0x02, session: 0x53AB, Data([answer, 0, 0, 0, 0, 0, 0, 0])) }

    mutating func say(_ blocks: [AtemBlock]) -> Data {
        defer { nextID += 1 }
        return Self.packet(0x01, session: session, id: nextID, blocks.reduce(into: Data()) { $0.append($1.encoded) })
    }

    /// Takes a packet from StageView; the receipt for it, if it wants one.
    mutating func hear(_ packet: Data) -> Data? {
        let flags = packet.be16(0)! >> 11
        if flags & 0x10 != 0 { acked = packet.be16(4)! }
        guard flags & 0x01 != 0 else { return nil }
        let id = packet.be16(10)!
        if id == last + 1 {
            last = id
            done += AtemBlock.read(Data(packet.dropFirst(12)))
        }
        return Self.packet(0x10, session: session, acked: last)
    }
}

private func bytes(_ hex: String) -> Data {
    let digits = Array(hex)
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}

final class AtemTests: XCTestCase {
    private var atem = FakeAtem()
    private var link = AtemLink(now: 0)

    private func connect() {
        for packet in link.receive(atem.welcome(), now: 0).send { _ = atem.hear(packet) }
        XCTAssertEqual(link.phase, .connected)
    }

    // MARK: Status

    /// Real messages from an ATEM Mini Extreme ISO, leftovers after the names and all.
    func testReadsInputs() {
        var state = AtemState()
        state.read(AtemBlock(name: "InPr", payload: bytes("000643616d6572612036006e4154454d204d696e692043414d36016d000200020000ff01")))
        state.read(AtemBlock(name: "InPr", payload: bytes("17705375706572536f75726365000b010000001e001e53535243010101000100061efb01")))
        state.read(AtemBlock(name: "InPr", payload: bytes("0000426c61636b000000000000000000000000000000424c4b000100010001000100ff01")))
        XCTAssertEqual(state.inputs.map(\.name), ["Camera 6", "SuperSource", "Black"])
        XCTAssertEqual(state.inputs.first?.shortName, "CAM6")
        XCTAssertEqual(state.switchable.map(\.id), [6, 6000])
        state.read(AtemBlock(name: "PrgI", payload: Data([0, 0, 0, 6])))
        XCTAssertEqual(state.name(state.program), "Camera 6")
        // The second program on bigger switchers isn't followed.
        state.read(AtemBlock(name: "PrgI", payload: Data([1, 0, 0, 0])))
        XCTAssertEqual(state.program, 6)
    }

    func testRecordingAndStreaming() {
        func onAir(_ name: String, _ bits: UInt16) -> Bool {
            var state = AtemState(), data = Data()
            data.append(be: bits)
            state.read(AtemBlock(name: name, payload: data))
            return state.onAir
        }
        XCTAssertFalse(onAir("RTMS", 0x02))  // idle, as the real one reported
        XCTAssertTrue(onAir("RTMS", 0x03))
        XCTAssertTrue(onAir("RTMS", 0x82))   // stopping
        XCTAssertFalse(onAir("RTMS", 0x00))  // no disk
        XCTAssertFalse(onAir("StRS", 0x01))  // idle, as the real one reported
        XCTAssertTrue(onAir("StRS", 0x02))   // connecting
        XCTAssertTrue(onAir("StRS", 0x04))
        XCTAssertTrue(onAir("StRS", 0x24))   // stopping
    }

    func testTheStreamKeyIsNeverRead() {
        let body = AtemBlock(name: "SRSU", payload: Data("secret".utf8)).encoded + AtemBlock(name: "SAth", payload: Data("secret".utf8)).encoded
            + AtemBlock(name: "InCm", payload: Data(count: 4)).encoded
        XCTAssertEqual(AtemBlock.read(body).map(\.name), ["InCm"])
    }

    func testBrokenPacketsAreIgnored() {
        XCTAssertEqual(AtemBlock.read(Data([0, 3, 0, 0])), [])
        XCTAssertEqual(AtemBlock.read(Data([0xFF, 0xFF, 0, 0, 65, 65, 65, 65])), [])
        connect()
        XCTAssertTrue(link.receive(Data(), now: 1).send.isEmpty)
        XCTAssertTrue(link.receive(Data([0x08, 0xFF, 1]), now: 1).send.isEmpty)
        var state = AtemState()
        for name in ["_pin", "InPr", "PrgI", "PrvI", "TrPs", "RTMS", "StRS"] { state.read(AtemBlock(name: name, payload: Data())) }
        XCTAssertEqual(state, AtemState())
    }

    // MARK: The conversation

    func testEverythingGetsAReceipt() {
        connect()
        let block = AtemBlock(name: "PrgI", payload: Data([0, 0, 0, 2]))
        let reply = link.receive(atem.say([block]), now: 1)
        XCTAssertEqual(reply.blocks, [block])
        reply.send.forEach { _ = atem.hear($0) }
        XCTAssertEqual(atem.acked, 1)
    }

    func testARepeatIsReceiptedButNotReadAgain() {
        connect()
        let packet = atem.say([AtemBlock(name: "PrgI", payload: Data([0, 0, 0, 2]))])
        _ = link.receive(packet, now: 1)
        let again = link.receive(packet, now: 1.1)
        XCTAssertTrue(again.blocks.isEmpty)
        XCTAssertEqual(again.send.count, 1)
    }

    func testAMissingPacketIsWaitedFor() {
        connect()
        let first = atem.say([AtemBlock(name: "PrgI", payload: Data([0, 0, 0, 1]))])
        let second = atem.say([AtemBlock(name: "PrgI", payload: Data([0, 0, 0, 2]))])
        let early = link.receive(second, now: 1)
        XCTAssertTrue(early.blocks.isEmpty)
        XCTAssertTrue(early.send.isEmpty)
        XCTAssertEqual(link.receive(first, now: 1.1).blocks.count, 1)
        XCTAssertEqual(link.receive(second, now: 1.2).blocks.count, 1)
    }

    func testALostReceiptDoesNotSwitchTwice() throws {
        connect()
        let packet = try XCTUnwrap(link.send(AtemSwitcher.commands(to: 3, style: .transition), now: 1))
        _ = atem.hear(packet)  // its receipt never arrives
        let again = link.tick(now: 1.2)
        XCTAssertEqual(again, [packet])
        let receipt = try XCTUnwrap(atem.hear(again[0]))
        XCTAssertEqual(atem.done, [.preview(3), .auto])
        _ = link.receive(receipt, now: 1.3)
        XCTAssertTrue(link.tick(now: 1.5).isEmpty)
    }

    func testCommandsAreNotKeptForLater() {
        XCTAssertNil(link.send([.program(1)], now: 0))
        connect()
        _ = link.send([.program(1)], now: 0)
        var now = 0.0
        while link.phase != .lost, now < 4 { now += 0.11; _ = link.tick(now: now) }
        XCTAssertEqual(link.phase, .lost)
        XCTAssertNil(link.send([.program(1)], now: now))
        XCTAssertTrue(link.tick(now: now + 1).isEmpty)
    }

    func testSilenceAndRefusalEndTheConnection() {
        connect()
        _ = link.tick(now: 4)
        XCTAssertEqual(link.phase, .connected)
        _ = link.tick(now: 5.5)
        XCTAssertEqual(link.phase, .lost)
        var refused = AtemLink(now: 0)
        _ = refused.receive(atem.welcome(3), now: 0)
        XCTAssertEqual(refused.phase, .lost)
    }

    func testNumbersWrapRound() throws {
        connect()
        for _ in 1..<(1 << 15) {
            let packet = try XCTUnwrap(link.send([.auto], now: 0))
            _ = link.receive(FakeAtem.packet(0x10, session: 1, acked: packet.be16(10)!), now: 0)
        }
        let wrapped = try XCTUnwrap(link.send([.auto], now: 0))
        XCTAssertEqual(wrapped.be16(10), 0)
        _ = link.receive(FakeAtem.packet(0x10, session: 1, acked: 0), now: 0)
        XCTAssertTrue(link.tick(now: 1).isEmpty)
    }

    // MARK: Recording together

    private func ready(_ name: String? = "Showreel") -> AtemState {
        var state = AtemState()
        state.read(AtemBlock(name: "RTMS", payload: bytes("0002000000002603")))
        state.recordingName = name
        return state
    }

    func testReadsTheRealFileNameAndDrive() {
        var state = AtemState()
        XCTAssertNotNil(state.recordProblem)
        state.read(AtemBlock(name: "RMSu", payload: bytes("53686f777265656c000000000050727000000800000000000020000043436450")))
        state.read(AtemBlock(name: "RTMS", payload: bytes("0002000000002603")))
        XCTAssertEqual(state.recordingName, "Showreel")
        XCTAssertNil(state.recordProblem)
        state.read(AtemBlock(name: "RTMS", payload: bytes("0000000000000000")))
        XCTAssertEqual(state.recordProblem, "the ATEM has no drive to record on")
        state.read(AtemBlock(name: "RTMS", payload: bytes("0004000000000000")))
        XCTAssertEqual(state.recordProblem, "the ATEM's drive is full")
    }

    func testRecordsWithTheSameNameThenPutsItsOwnBack() {
        var recording = AtemRecording(), state = ready()
        XCTAssertEqual(recording.begin(name: "Lighting", state: state, connected: true, now: 0), [.recordingName("Lighting")])
        XCTAssertEqual(recording.follow(state, connected: true, now: 0.1), [])
        state.recordingName = "Lighting"
        XCTAssertEqual(recording.follow(state, connected: true, now: 0.2), [.record(true)])
        XCTAssertEqual(recording.follow(state, connected: true, now: 0.3), [])
        state.recording = true
        XCTAssertEqual(recording.follow(state, connected: true, now: 0.5), [])
        XCTAssertEqual(recording.phase, .running)
        XCTAssertEqual(recording.end(connected: true, now: 60), [.record(false)])
        XCTAssertEqual(recording.end(connected: true, now: 60), [])
        XCTAssertEqual(recording.follow(state, connected: true, now: 62), [])
        state.recording = false
        XCTAssertEqual(recording.follow(state, connected: true, now: 63), [.recordingName("Showreel")])
        XCTAssertEqual(recording.phase, .idle)
        XCTAssertNil(recording.note)
    }

    func testLeavesARecordingItDidNotStart() {
        var recording = AtemRecording(), state = ready()
        state.recording = true
        XCTAssertEqual(recording.begin(name: "A", state: state, connected: true, now: 0), [])
        XCTAssertNotNil(recording.note)
        XCTAssertEqual(recording.end(connected: true, now: 9), [])
    }

    func testSaysWhyTheAtemIsNotRecording() {
        for (state, connected) in [(ready(), false), (AtemState(), true)] {
            var recording = AtemRecording()
            XCTAssertEqual(recording.begin(name: "A", state: state, connected: connected, now: 0), [])
            XCTAssertNotNil(recording.note)
            XCTAssertEqual(recording.phase, .idle)
        }
    }

    func testRecordsAnywayWhenTheNameDoesNotTake() {
        var recording = AtemRecording()
        _ = recording.begin(name: "A", state: ready(), connected: true, now: 0)
        XCTAssertEqual(recording.follow(ready(), connected: true, now: 2), [.record(true)])
        XCTAssertNotNil(recording.note)
    }

    func testNeverStartingIsNoticedAndNotLeftToStartLate() {
        var recording = AtemRecording()
        _ = recording.begin(name: "A", state: ready(), connected: true, now: 0)
        _ = recording.follow(ready("A"), connected: true, now: 0.1)
        XCTAssertEqual(recording.follow(ready("A"), connected: true, now: 6), [.record(false), .recordingName("Showreel")])
        XCTAssertNotNil(recording.note)
    }

    func testCancellingTheCountdown() {
        // Before it was told to record: only the name goes back.
        var early = AtemRecording()
        _ = early.begin(name: "A", state: ready(), connected: true, now: 0)
        XCTAssertEqual(early.end(connected: true, now: 0.05), [.recordingName("Showreel")])
        // Just after: it's stopped, even though it hasn't said it's recording yet.
        var late = AtemRecording()
        _ = late.begin(name: "A", state: ready(), connected: true, now: 0)
        _ = late.follow(ready("A"), connected: true, now: 0.1)
        XCTAssertEqual(late.end(connected: true, now: 0.2), [.record(false)])
        XCTAssertEqual(late.follow(ready("A"), connected: true, now: 0.3), [])
        XCTAssertEqual(late.follow(ready("A"), connected: true, now: 1.5), [.recordingName("Showreel")])
    }

    func testLosingTheAtemMidRecordingIsSaid() {
        var recording = AtemRecording(), state = ready("A")
        _ = recording.begin(name: "A", state: state, connected: true, now: 0)
        _ = recording.follow(state, connected: true, now: 0.1)
        state.recording = true
        _ = recording.follow(state, connected: true, now: 0.2)
        XCTAssertEqual(recording.follow(state, connected: false, now: 30), [])
        XCTAssertEqual(recording.phase, .running)
        XCTAssertEqual(recording.end(connected: false, now: 40), [])
        XCTAssertNotNil(recording.note)
    }

    func testFileNames() {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let name = AtemRecording.fileName("Dr. Smith: v2.0 / part?", at: date)
        XCTAssertTrue(name.hasPrefix("Dr Smith- v2-0 - part 20"), name)
        XCTAssertFalse(name.contains("."))
        let long = AtemRecording.fileName(String(repeating: "\u{0645}\u{1F44D}\u{1F3FD}", count: 60), at: date)
        XCTAssertLessThanOrEqual(long.utf8.count + " (part 12)".utf8.count, 127)
        // What StageView names its own file is what the ATEM is sent, unchanged.
        XCTAssertEqual(AtemRecording.safe(name), name)
        XCTAssertEqual(AtemRecording.safe(long), long)
        XCTAssertEqual(AtemRecording.safe("..."), "StageView")
    }

    func testRecordingCommands() {
        let block = AtemBlock.recordingName("Take")
        XCTAssertEqual(block.payload.count, 144)
        XCTAssertEqual(block.payload.prefix(6), Data([1]) + Data("Take".utf8) + Data([0]))
        XCTAssertEqual(AtemBlock.recordingName(String(repeating: "x", count: 300)).payload.count, 144)
        XCTAssertEqual(AtemBlock.record(true).payload, Data([1, 0, 0, 0]))
    }

    // MARK: Switching

    func testCommands() {
        XCTAssertEqual(AtemSwitcher.commands(to: 6000, style: .cut), [AtemBlock(name: "CPgI", payload: Data([0, 0, 0x17, 0x70]))])
        XCTAssertEqual(AtemSwitcher.commands(to: 2, style: .transition).map(\.name), ["CPvI", "DAut"])
        XCTAssertEqual(AtemBlock.program(2).encoded, Data([0, 12, 0, 0]) + Data("CPgI".utf8) + Data([0, 0, 0, 2]))
    }

    func testACanonWaitsUntilTheAtemIsKnownToBeOffAir() {
        XCTAssertTrue(AtemSwitcher.holds(enabled: true, settling: true, onAir: false))
        XCTAssertTrue(AtemSwitcher.holds(enabled: true, settling: false, onAir: true))
        XCTAssertFalse(AtemSwitcher.holds(enabled: true, settling: false, onAir: false))
        XCTAssertFalse(AtemSwitcher.holds(enabled: false, settling: false, onAir: true))
    }

    func testOffAndWithoutAnAddressUntilSetUp() throws {
        let name = "AtemTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let switcher = AtemSwitcher(defaults: defaults)
        switcher.start()
        XCTAssertEqual(switcher.phase, .off)
        switcher.enabled = true
        XCTAssertEqual(switcher.phase, .needsAddress)
        XCTAssertFalse(switcher.holdsCameras)
    }

    /// Reads a real switcher for a few seconds, sending no commands: STAGEVIEW_ATEM=192.168.1.50 swift test --filter testRealSwitcher
    func testRealSwitcher() throws {
        guard let address = ProcessInfo.processInfo.environment["STAGEVIEW_ATEM"] else { throw XCTSkip("Set STAGEVIEW_ATEM to an ATEM's address") }
        let name = "AtemTests.real"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(address, forKey: "atemAddress")
        let switcher = AtemSwitcher(defaults: defaults)
        switcher.enabled = true
        XCTAssertTrue(switcher.holdsCameras)
        // Longer than the silence that ends a connection, so receipts have to be working.
        RunLoop.main.run(until: Date().addingTimeInterval(12))
        print("\(switcher.phase), \(switcher.state.model), live: \(switcher.liveName ?? "none"), can switch to: \(switcher.state.switchable.map(\.name)), "
              + "recording: \(switcher.state.recording), streaming: \(switcher.state.streaming), holds cameras: \(switcher.holdsCameras)")
        XCTAssertEqual(switcher.phase, .connected)
        XCTAssertEqual(switcher.holdsCameras, switcher.state.onAir)
        switcher.enabled = false
    }
}
