import XCTest
@testable import StageView

/// Behaves as the EOS R did: settings over GetEvent, and its HDMI picture dark unless a
/// connected Mac has control.
private final class FakeCanon: CanonTransport {
    var values: [UInt32: UInt32] = [0xD103: 0x63, 0xD101: 0x20, 0xD102: 0x68, 0xD109: 9, 0xD10A: 4000]
    var choices: [UInt32: [UInt32]] = [0xD103: [0x00, 0x60, 0x63, 0x65], 0xD109: [0, 1, 9]]
    var inControl = false
    var ignoresChanges = false
    var refuses: Set<UInt16> = []
    var sent: [UInt16] = []
    private var news: [Data] = []

    var pictureShowing: Bool { inControl }

    func send(_ code: UInt16, _ parameters: [UInt32], data: Data?) throws -> Data {
        sent.append(code)
        if refuses.contains(code) { throw CanonProblem("refused") }
        switch code {
        case CanonPTP.setRemoteMode:
            inControl = parameters[0] != 0
        case CanonPTP.setEventMode where parameters[0] == 1:
            news = [values.map { canonRecord(0xC189, [$0.key, $0.value]) }.reduce(Data(), +)
                    + choices.map { canonRecord(0xC18A, [$0.key, 3, UInt32($0.value.count)] + $0.value) }.reduce(Data(), +)]
        case CanonPTP.setProperty:
            let data = try XCTUnwrap(data)
            let property = try XCTUnwrap(data.u32(4)), value = try XCTUnwrap(data.u32(8))
            if !ignoresChanges {
                values[property] = value
                news.append(canonRecord(0xC189, [property, value]))
            }
        case CanonPTP.getEvent:
            return news.isEmpty ? canonRecord(0, []) : news.removeFirst()
        default: break
        }
        return Data()
    }
}

private func canonRecord(_ type: UInt32, _ words: [UInt32]) -> Data {
    ([UInt32(8 + words.count * 4), type] + words).reduce(into: Data()) { $0.append(le: $1) }
}

final class CanonCameraTests: XCTestCase {
    private let fake = FakeCanon()
    private lazy var session = CanonSession(transport: fake, remoteMode: 1, pause: { _ in })

    func testControlIsTheFirstThingAskedFor() throws {
        try session.takeControl()
        XCTAssertEqual(fake.sent.first, CanonPTP.setRemoteMode)
        XCTAssertTrue(fake.pictureShowing)
        XCTAssertEqual(session.state.value(.iso), 0x63)
        XCTAssertEqual(session.state.options(.iso), [0x00, 0x60, 0x63, 0x65])
    }

    func testAChangeIsConfirmedByTheCameraAndKeepsThePicture() throws {
        try session.takeControl()
        try session.change(.iso, to: 0x65)
        XCTAssertEqual(session.state.value(.iso), 0x65)
        XCTAssertTrue(fake.pictureShowing)
    }

    func testAChangeTheCameraIgnoresIsReported() throws {
        try session.takeControl()
        fake.ignoresChanges = true
        XCTAssertThrowsError(try session.change(.iso, to: 0x65)) {
            XCTAssertEqual($0 as? CanonProblem, CanonProblem("ISO didn't change. The camera is still on 1000."))
        }
    }

    func testAValueTheCameraDoesNotOfferIsNeverSent() throws {
        try session.takeControl()
        XCTAssertThrowsError(try session.change(.iso, to: 0x70))
        XCTAssertThrowsError(try session.change(.aperture, to: 0x23))  // no choices offered
        XCTAssertFalse(fake.sent.contains(CanonPTP.setProperty))
    }

    func testLettingGoLeavesThePictureOn() throws {
        try session.takeControl()
        session.release()
        XCTAssertTrue(fake.pictureShowing)
    }

    func testLettingGoTriesEveryStep() throws {
        fake.refuses = [CanonPTP.setRemoteMode]
        session.release()
        XCTAssertEqual(fake.sent, [CanonPTP.setRemoteMode, CanonPTP.setRemoteMode, CanonPTP.setEventMode])
    }

    func testColourTemperatureShowsOnlyWhenWhiteBalanceUsesIt() throws {
        try session.takeControl()
        XCTAssertEqual(session.state.shown, [.iso, .aperture, .shutter, .whiteBalance, .colorTemperature])
        try session.change(.whiteBalance, to: 1)
        XCTAssertEqual(session.state.shown, [.iso, .aperture, .shutter, .whiteBalance])
    }

    func testBrokenMessagesAreIgnored() {
        var state = CanonState()
        XCTAssertEqual(state.read(Data()), 0)
        XCTAssertEqual(state.read(Data([1, 2, 3])), 0)
        XCTAssertEqual(state.read(Data(canonRecord(0xC189, [0xD103, 0x63]).dropLast(2))), 0)
        // A list that says it's longer than its record.
        state.read(canonRecord(0xC18A, [0xD103, 3, 99, 1]))
        // Lengths near the limit, and records too short for what they claim to be.
        state.read(Data([0xFF, 0xFF, 0xFF, 0xFF, 0x89, 0xC1, 0, 0, 0, 0, 0, 0]))
        state.read(canonRecord(0xC189, []))
        state.read(canonRecord(0xC18A, [0xD103]))
        XCTAssertEqual(state, CanonState())
    }

    func testTwoByteValuesAndSlicesAreRead() {
        var short = Data()
        short.append(le: UInt32(14)); short.append(le: UInt32(0xC189)); short.append(le: UInt32(0xD101)); short.append(le: UInt16(0x20))
        var state = CanonState()
        state.read((Data([9, 9]) + short).dropFirst(2))
        XCTAssertEqual(state.value(.aperture), 0x20)
    }

    func testCodesWithoutWordsAreNotOffered() {
        var state = CanonState()
        state.read(canonRecord(0xC18A, [0xD103, 3, 2, 0x63, 0x01]))
        XCTAssertEqual(state.options(.iso), [0x63])
    }

    func testLabels() {
        XCTAssertEqual(CanonSetting.iso.label(0x63), "1000")
        XCTAssertEqual(CanonSetting.aperture.label(0x20), "f/2.8")
        XCTAssertEqual(CanonSetting.shutter.label(0x68), "1/125")
        XCTAssertEqual(CanonSetting.whiteBalance.label(6), "Custom")
        XCTAssertEqual(CanonSetting.colorTemperature.label(4000), "4000 K")
        XCTAssertNil(CanonSetting.shutter.label(0x01))
    }

    func testOnlyTheTestedModelConnectsOnItsOwn() {
        XCTAssertTrue(CanonModel(product: 0x32DA).tested)
        XCTAssertFalse(CanonModel(product: 0x330C).tested)
        let unknown = CanonModel(product: 1, reportedName: "Canon Digital Camera")
        XCTAssertFalse(unknown.tested)
        XCTAssertEqual(unknown.name, "Canon Digital Camera")
        XCTAssertEqual(CanonModel(product: 0x32D2).remoteMode, 0x15)   // EOS M50
        XCTAssertEqual(CanonModel(product: 0x32E7).remoteMode, 1)      // EOS M6 Mark II
    }

    func testTheAnswerIsFoundWhicheverWayRoundItComes() throws {
        func response(_ code: UInt16) -> Data {
            var data = Data()
            data.append(le: UInt32(12)); data.append(le: UInt16(3)); data.append(le: code); data.append(le: UInt32(1))
            return data
        }
        let content = Data([1, 2, 3])
        XCTAssertEqual(try CanonUSB.payload(content, response(CanonPTP.ok)), content)
        XCTAssertEqual(try CanonUSB.payload(response(CanonPTP.ok), content), content)
        XCTAssertThrowsError(try CanonUSB.payload(content, response(0x2019)))
        XCTAssertThrowsError(try CanonUSB.payload(Data(), Data()))
    }

    func testOffUntilTurnedOnAndRemembered() throws {
        let name = "CanonCameraTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(CanonStudio(defaults: defaults).enabled)
        defaults.set(true, forKey: CanonStudio.enabledKey)
        XCTAssertTrue(CanonStudio(defaults: defaults).enabled)
    }

    func testLettingGoWithNoCamerasFinishes() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CanonCameraTests.empty"))
        let finished = expectation(description: "finished")
        CanonStudio(defaults: defaults).letGo { finished.fulfill() }
        wait(for: [finished], timeout: 2)
    }
}
