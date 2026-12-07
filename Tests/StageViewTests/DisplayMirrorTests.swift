import CoreGraphics
import XCTest
@testable import StageView

/// Three monitors like the studio: main (1), prompter (2), TV (3).
private final class FakeDisplays: DisplayConfigurator {
    var displays: [DisplayInfo]
    var calls: [(CGDirectDisplayID, CGDirectDisplayID?)] = []
    var succeeds = true

    static let mainID: CGDirectDisplayID = 1, prompterID: CGDirectDisplayID = 2, tvID: CGDirectDisplayID = 3
    static let main = DisplayIdentity(vendor: 1, model: 10, serial: 100)
    static let prompter = DisplayIdentity(vendor: 2, model: 20, serial: 200)
    static let tv = DisplayIdentity(vendor: 3, model: 30, serial: 300)

    init() {
        displays = [DisplayInfo(id: Self.mainID, identity: Self.main, isMain: true),
                    DisplayInfo(id: Self.prompterID, identity: Self.prompter, isMain: false),
                    DisplayInfo(id: Self.tvID, identity: Self.tv, isMain: false)]
    }

    func onlineDisplays() -> [DisplayInfo] { displays }

    func setMirror(_ display: CGDirectDisplayID, of master: CGDirectDisplayID?) -> Bool {
        calls.append((display, master))
        guard succeeds, let index = displays.firstIndex(where: { $0.id == display }) else { return false }
        displays[index].mirrors = master
        return true
    }
}

final class DisplayMirrorLogicTests: XCTestCase {
    private let displays = FakeDisplays().displays

    private func status(_ displays: [DisplayInfo], chosen: Bool = true, identity: DisplayIdentity? = FakeDisplays.prompter,
                        lastID: CGDirectDisplayID? = nil, backdrop: CGDirectDisplayID? = FakeDisplays.tvID) -> MirrorStatus {
        MirrorLogic.status(displays: displays, prompterChosen: chosen, prompterIdentity: identity, prompterLastID: lastID,
                           backdropID: backdrop)
    }

    func testMasterIsMainAndTargetIsPrompter() {
        let s = status(displays)
        XCTAssertEqual(s.master, FakeDisplays.mainID)
        XCTAssertEqual(s.target, FakeDisplays.prompterID)
        XCTAssertFalse(s.isMirrored)
        XCTAssertTrue(s.canToggle)
    }

    func testFindsPrompterByIdentityWhenItsIDChanged() {
        var moved = displays
        moved[1].id = 77
        XCTAssertEqual(status(moved, lastID: FakeDisplays.prompterID).target, 77)
        // Two identical monitors: the one with the last known ID wins.
        var twins = displays
        twins.append(DisplayInfo(id: 9, identity: FakeDisplays.prompter, isMain: false))
        XCTAssertEqual(status(twins, lastID: 9).target, 9)
        XCTAssertEqual(status(twins, lastID: nil).target, FakeDisplays.prompterID)
    }

    func testDisabledReasons() {
        XCTAssertEqual(status(displays, chosen: false).disabledReason, MirrorLogic.pickPrompter)
        let unplugged = displays.filter { $0.id != FakeDisplays.prompterID }
        XCTAssertEqual(status(unplugged).disabledReason, MirrorLogic.prompterMissing)
        XCTAssertEqual(status(displays, identity: nil).disabledReason, MirrorLogic.prompterMissing, "never seen as its own screen")
        XCTAssertEqual(status(displays, identity: FakeDisplays.main).disabledReason, MirrorLogic.prompterIsMain)
        // The TV/backdrop is never touched: not as the target, and not as the master.
        XCTAssertEqual(status(displays, identity: FakeDisplays.tv).disabledReason, MirrorLogic.prompterIsBackdrop)
        XCTAssertEqual(status(displays, backdrop: FakeDisplays.mainID).disabledReason, MirrorLogic.mainIsBackdrop)
        var elsewhere = displays
        elsewhere[1].mirrors = FakeDisplays.tvID
        XCTAssertEqual(status(elsewhere).disabledReason, MirrorLogic.mirroredElsewhere)
    }

    func testStateFollowsMacOSIncludingSystemSettings() {
        var mirrored = displays
        mirrored[1].mirrors = FakeDisplays.mainID  // e.g. set in System Settings → Displays
        let s = status(mirrored)
        XCTAssertTrue(s.isMirrored)
        XCTAssertTrue(s.canToggle, "turning mirroring off is always allowed")
        XCTAssertTrue(status(mirrored, backdrop: FakeDisplays.mainID).canToggle)
    }

    func testRecordingGuard() {
        let off = status(displays)
        XCTAssertEqual(MirrorLogic.decide(.toggle, status: off, recording: false, fromRemote: false), .proceed(on: true))
        XCTAssertEqual(MirrorLogic.decide(.on, status: off, recording: false, fromRemote: true), .proceed(on: true))
        XCTAssertEqual(MirrorLogic.decide(.off, status: off, recording: false, fromRemote: false), .nothing)
        XCTAssertEqual(MirrorLogic.decide(.toggle, status: off, recording: true, fromRemote: false),
                       .confirm(on: true, message: MirrorLogic.recordingWarning))
        XCTAssertEqual(MirrorLogic.decide(.toggle, status: off, recording: true, fromRemote: true),
                       .refuse(MirrorLogic.remoteWhileRecording))
        // Already where it was asked to be: nothing, even while recording.
        XCTAssertEqual(MirrorLogic.decide(.off, status: off, recording: true, fromRemote: true), .nothing)
        let disabled = status(displays, chosen: false)
        XCTAssertEqual(MirrorLogic.decide(.on, status: disabled, recording: false, fromRemote: false),
                       .refuse(MirrorLogic.pickPrompter))
    }

    func testPrompterWindowRestoreDecision() {
        XCTAssertTrue(MirrorLogic.showsPrompterWindow(prompterOn: true, screenAvailable: true, mirrored: false))
        XCTAssertFalse(MirrorLogic.showsPrompterWindow(prompterOn: true, screenAvailable: true, mirrored: true))
        XCTAssertFalse(MirrorLogic.showsPrompterWindow(prompterOn: false, screenAvailable: true, mirrored: false))
        XCTAssertFalse(MirrorLogic.showsPrompterWindow(prompterOn: true, screenAvailable: false, mirrored: false))
    }
}

final class DisplayMirrorTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "mirror-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private let identities: (CGDirectDisplayID) -> DisplayIdentity = { id in
        [FakeDisplays.mainID: FakeDisplays.main, FakeDisplays.prompterID: FakeDisplays.prompter][id] ?? FakeDisplays.tv
    }

    func testMirrorsAndUnmirrorsOnlyThePrompter() {
        let fake = FakeDisplays()
        let mirror = DisplayMirror(displays: fake, defaults: defaults())
        mirror.refresh(prompterChosen: true, prompterScreenID: FakeDisplays.prompterID, backdropID: FakeDisplays.tvID,
                       identityOf: identities)
        XCTAssertTrue(mirror.apply(on: true))
        XCTAssertTrue(mirror.isMirrored)
        // While mirrored the prompter isn't its own screen any more: it's found by its saved identity.
        mirror.refresh(prompterChosen: true, prompterScreenID: nil, backdropID: FakeDisplays.tvID, identityOf: identities)
        XCTAssertTrue(mirror.isMirrored)
        XCTAssertTrue(mirror.apply(on: false))
        XCTAssertFalse(mirror.isMirrored)
        XCTAssertEqual(fake.calls.map(\.0), [FakeDisplays.prompterID, FakeDisplays.prompterID])
        XCTAssertEqual(fake.calls.map(\.1), [FakeDisplays.mainID, nil])
        XCTAssertFalse(fake.calls.contains { $0.0 == FakeDisplays.tvID || $0.0 == FakeDisplays.mainID }, "TV and main never reconfigured")
    }

    func testFailureIsReported() {
        let fake = FakeDisplays()
        fake.succeeds = false
        let mirror = DisplayMirror(displays: fake, defaults: defaults())
        mirror.refresh(prompterChosen: true, prompterScreenID: FakeDisplays.prompterID, backdropID: nil, identityOf: identities)
        XCTAssertFalse(mirror.apply(on: true))
        XCTAssertFalse(mirror.isMirrored)
        XCTAssertNotNil(mirror.lastError)
    }

    func testUnpluggedPrompterDisablesControl() {
        let fake = FakeDisplays()
        let mirror = DisplayMirror(displays: fake, defaults: defaults())
        mirror.refresh(prompterChosen: true, prompterScreenID: FakeDisplays.prompterID, backdropID: nil, identityOf: identities)
        XCTAssertTrue(mirror.status.canToggle)
        fake.displays.removeAll { $0.id == FakeDisplays.prompterID }
        mirror.refresh(prompterChosen: true, prompterScreenID: nil, backdropID: nil, identityOf: identities)
        XCTAssertEqual(mirror.status.disabledReason, MirrorLogic.prompterMissing)
        XCTAssertFalse(mirror.apply(on: true) && mirror.isMirrored)
    }
}
