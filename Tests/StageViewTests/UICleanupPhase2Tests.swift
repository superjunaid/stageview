import XCTest
@testable import StageView

// StageView 0.17, UI cleanup phase 2: Settings → Camera as Picture Quality's one home (with Off
// in the Look menu), Finishing folded into Recording, one off switch for the backdrop, the
// device status line, and the settings the app keeps.

final class LookChoiceMigrationTests: XCTestCase {
    /// A 0.16 look as it's stored, with the old on/off switch.
    private func stored(enabled: Bool, preset: String, contrast: Double = 0.08) throws -> CameraLook {
        let json = #"{"version":1,"enabled":\#(enabled),"preset":"\#(preset)","settings":{"contrast":\#(contrast)}}"#
        return try JSONDecoder().decode(CameraLook.self, from: Data(json.utf8))
    }

    func testTheOldSwitchShowsAsOffOrThePreset() throws {
        XCTAssertEqual(LookChoice(try stored(enabled: false, preset: "broadcast")), .off)
        XCTAssertEqual(LookChoice(try stored(enabled: true, preset: "broadcast")), .preset(.broadcast))
        XCTAssertEqual(LookChoice(try stored(enabled: true, preset: "custom", contrast: 0.2)), .preset(.custom))
        // Never stored: off, as before.
        XCTAssertEqual(LookChoice(.default), .off)
        XCTAssertEqual(LookChoice.all.first, .off)
        XCTAssertEqual(LookChoice.all.map(\.label), ["Off", "Natural", "Broadcast", "Warm Studio", "Vibrant", "Custom"])
    }

    func testOffKeepsThePresetForNextTime() throws {
        let old = try stored(enabled: true, preset: "warmStudio")
        let off = LookChoice.off.applied(to: old)
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.preset, .warmStudio)
        XCTAssertEqual(off.settings, old.settings)
        XCTAssertTrue(off.effective.isNeutral, "Off is the untouched picture")
        let vibrant = LookChoice.preset(.vibrant).applied(to: off)
        XCTAssertTrue(vibrant.enabled)
        XCTAssertEqual(vibrant.settings, LookPreset.vibrant.settings)
        // Custom turns the look on with the values it has.
        let custom = LookChoice.preset(.custom).applied(to: off)
        XCTAssertTrue(custom.enabled)
        XCTAssertEqual(custom.settings, old.settings)
    }

    func testTheChoiceIsSavedInTheSameKeysOlderVersionsRead() throws {
        let defaults = TestDefaults.fresh("look-choice")
        let store = CameraLookStore(defaults: defaults)
        store.setLook(try stored(enabled: true, preset: "broadcast"), for: "canon")
        let look = PictureLook(processor: LookProcessor(), store: store, cameraID: "canon")
        XCTAssertEqual(look.choice, .preset(.broadcast))
        look.showingBefore = true
        look.choose(.off)
        XCTAssertEqual(look.choice, .off)
        XCTAssertFalse(look.showingBefore, "Before means nothing with the look off")
        let saved = CameraLookStore(defaults: defaults).look(for: "canon")
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(saved.preset, .broadcast)
        XCTAssertNotNil(defaults.dictionary(forKey: CameraLookStore.perCameraKey))
        XCTAssertNotNil(defaults.data(forKey: CameraLookStore.globalKey))
        look.choose(.preset(.natural))
        XCTAssertTrue(CameraLookStore(defaults: defaults).look(for: "canon").enabled)
    }
}

final class SettingsRoutingTests: XCTestCase {
    func testThePreviewButtonOpensCameraAtPictureQuality() {
        XCTAssertEqual(PictureQualityButton.route, SettingsRoute(tab: .camera, section: .pictureQuality))
        let show = ShowController()
        show.route(PictureQualityButton.route)
        XCTAssertEqual(show.settingsTab, .camera)
        XCTAssertEqual(show.settingsSection, .pictureQuality)
        XCTAssertFalse(show.cameraAdvancedExpanded)
    }

    func testOtherLinksIntoSettings() {
        let show = ShowController()
        show.route(.signal)
        XCTAssertEqual(show.settingsTab, .camera)
        XCTAssertTrue(show.cameraAdvancedExpanded, "the signal report is under Advanced")
        show.route(.devices)
        XCTAssertEqual(show.settingsSection, .devices)
        show.route(.finishing)
        XCTAssertEqual(show.settingsTab, .recording)
        XCTAssertEqual(show.settingsSection, .finishing)
        show.route(.remote)
        XCTAssertEqual(show.settingsTab, .remote)
        XCTAssertNil(show.settingsSection)
    }

    func testEverySectionIsOnOneTab() {
        for section in SettingsAnchor.allCases {
            let tab = SettingsRoute.tab(for: section)
            XCTAssertTrue(ShowController.SettingsTab.allCases.contains(tab))
        }
        XCTAssertEqual(SettingsRoute.tab(for: .pictureQuality), .camera)
        XCTAssertEqual(SettingsRoute.tab(for: .greenScreen), .camera)
        XCTAssertEqual(SettingsRoute.tab(for: .finishing), .recording)
    }

    func testFinishingIsPartOfRecording() {
        XCTAssertEqual(ShowController.SettingsTab.allCases, [.screens, .prompter, .camera, .overlays, .recording, .remote, .podglue])
        XCTAssertNil(ShowController.SettingsTab(rawValue: "finishing"))
        // `-openSettings finishing` (scripts, docs) lands on Recording.
        XCTAssertEqual(ShowController.SettingsTab(argument: "finishing"), .recording)
        XCTAssertEqual(ShowController.SettingsTab(argument: "Camera"), .camera)
        XCTAssertNil(ShowController.SettingsTab(argument: "about"))
    }

    func testAdvancedSaysWhatsOn() {
        XCTAssertEqual(RecordingSettings.advancedTitle(on: [false, false, false]), "Advanced: extra files")
        XCTAssertEqual(RecordingSettings.advancedTitle(on: [true, false, true]), "Advanced: extra files (2 on)")
    }
}

final class BackdropControlTests: XCTestCase {
    func testRemoteActionsKeepTheirMeaning() {
        XCTAssertEqual(BackdropControl.remoteAction("blackout"), .blackout(.toggle))
        XCTAssertEqual(BackdropControl.remoteAction("clear"), .clear)
        XCTAssertNil(BackdropControl.remoteAction("go"))
        XCTAssertNil(BackdropControl.remoteAction("prompter-screen"))
        // Both are still in the API.
        XCTAssertTrue(RemoteServer.actions.isSuperset(of: ["blackout", "clear"]))
    }

    func testStatus() {
        XCTAssertEqual(BackdropControl.status(off: true, waitingFor: "TV", blackout: true, live: "Sky"), .off)
        XCTAssertEqual(BackdropControl.status(off: false, waitingFor: "TV", blackout: false, live: nil), .waiting("TV"))
        XCTAssertEqual(BackdropControl.status(off: false, waitingFor: nil, blackout: true, live: "Sky"), .blackout)
        XCTAssertEqual(BackdropControl.status(off: false, waitingFor: nil, blackout: false, live: "Sky"), .live("Sky"))
        XCTAssertEqual(BackdropControl.status(off: false, waitingFor: nil, blackout: false, live: nil), .empty)
    }

    func testOnePowerSwitchIsTheScreenChoice() {
        let off = ShowController.backdropOffName
        XCTAssertEqual(BackdropControl.screenName(for: .toggle, current: "SAMSUNG", last: "SAMSUNG"), off)
        XCTAssertEqual(BackdropControl.screenName(for: .toggle, current: off, last: "SAMSUNG"), "SAMSUNG")
        XCTAssertEqual(BackdropControl.screenName(for: .on, current: nil, last: "LG"), "LG")
        // Nothing to go back to, or already as asked: no change.
        XCTAssertNil(BackdropControl.screenName(for: .toggle, current: off, last: nil))
        XCTAssertNil(BackdropControl.screenName(for: .on, current: off, last: ""))
        XCTAssertNil(BackdropControl.screenName(for: .on, current: "SAMSUNG", last: "LG"))
        XCTAssertNil(BackdropControl.screenName(for: .off, current: off, last: "LG"))
        XCTAssertEqual(BackdropControl.powerTitle(off: true), "Turn Backdrop On")
        XCTAssertEqual(BackdropControl.powerTitle(off: false), "Turn Backdrop Off")
    }

    func testBlackoutAndClear() {
        let show = ShowController()
        show.perform(.blackout(.toggle))
        XCTAssertTrue(show.blackout)
        show.perform(.blackout(.on))
        XCTAssertTrue(show.blackout)
        show.perform(BackdropControl.remoteAction("blackout")!)
        XCTAssertFalse(show.blackout)
        show.perform(.clear)
        XCTAssertNil(show.live)
    }
}

final class DeviceStatusTests: XCTestCase {
    func testStatusLine() {
        let format = FormatChoice(width: 1920, height: 1080, pixelFormat: 0, fps: 30)
        XCTAssertEqual(DeviceStatus.text(camera: "Canon", format: format, microphone: "Shure MV7"), "Canon · 1080p30 · Mic: Shure MV7")
        XCTAssertEqual(DeviceStatus.text(camera: "No camera", format: nil, microphone: "No microphone"), "No camera · Mic: No microphone")
        XCTAssertEqual(DeviceStatus.shortFormat(width: 3840, height: 2160, fps: 29.97), "2160p30", "like SignalFormat.fps")
        XCTAssertEqual(DeviceStatus.shortFormat(width: 1280, height: 720, fps: 23.5), "720p23.50")
        XCTAssertEqual(DeviceStatus.shortFormat(width: 1280, height: 960, fps: 30), "1280×960 30")
        XCTAssertEqual(DeviceStatus.shortFormat(width: 1440, height: 1080, fps: 25), "1440×1080 25")
    }
}

final class PhoneRemotePageTests: XCTestCase {
    func testScriptControlsUseTheExistingActions() {
        let page = RemotePage.html
        for action in ["script-prev", "prompter", "script-next", "blackout", "clear", "record", "best", "next", "prev"] {
            XCTAssertTrue(page.contains("data-a=\"\(action)\""), action)
        }
        XCTAssertTrue(page.contains(">Rehearse<"))
        for action in RemotePageActions.used(in: page) {
            XCTAssertTrue(RemoteServer.actions.contains(action), action)
        }
    }
}

/// The data-a actions a page's buttons send.
enum RemotePageActions {
    static func used(in page: String) -> Set<String> {
        var actions: Set<String> = []
        var rest = Substring(page)
        while let start = rest.range(of: "data-a=\"") {
            rest = rest[start.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { break }
            let action = String(rest[..<end])
            if !action.contains("$") { actions.insert(action) }  // not the page script's own lookups
            rest = rest[end...]
        }
        return actions
    }
}

/// Every setting StageView keeps is still read and written under its own name (0.16 and 0.17
/// users keep their choices). New in phase 2: backdropLastScreen, for Turn Backdrop On.
final class StoredKeysTests: XCTestCase {
    static let keys = [
        "autoFinish", "backdropScreen", "backgroundBlur", "backgroundNames", "cameraFormatOverrides",
        "cameraFrameRateTarget", "cameraID", "cameraLookGlobal", "cameraLooks", "controlScreen", "deckFile",
        "deckSlide", "externalScriptTitles", "framingCenter", "framingCenteringHint", "framingGrid", "keyStrength",
        "libraryTab", "liveFile", "loudnessTarget", "microphoneID", "mode", "monitorMode", "overlayTarget",
        "playlistBookmarks", "podglueShow", "prompterFlip", "prompterMirror", "prompterMode", "prompterOn",
        "prompterScreen", "prompterScreenOpacity", "prompterSelfView", "prompterShowsScript", "prompterSpeed",
        "prompterTextMargin", "prompterTextSize", "recentDecks", "recordISO", "remoteEnabled", "remoteToken",
        "replaceBackground", "saveAudioFile", "saveCleanCopy", "scriptFolder", "scriptSource", "selectedScript",
        "transcribe", "useCountdown", "verticalVersion", "backdropLastScreen",
        // 0.18: web overlays.
        "webOverlays", "webOverlaysOn",
        // PodGlue: "Last take: move to Post-Prod".
        "podglueLastTakeMoves",
        // PodGlue's last good finishing preset.
        "finishingPreset",
    ]

    func testEveryKeyIsStillInUse() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/StageView")
        let text = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined()
        for key in Self.keys {
            XCTAssertTrue(text.contains("\"\(key)\""), key)
        }
        XCTAssertEqual(BackdropControl.lastScreenKey, "backdropLastScreen")
    }
}

final class CameraKeepAliveTests: XCTestCase {
    /// Since Record opens on the Script tab, the camera must not depend on the preview being visible.
    func testRecordAndPresentKeepTheCameraOn() {
        XCTAssertTrue(ShowController.Mode.record.keepsCameraOn)
        XCTAssertTrue(ShowController.Mode.present.keepsCameraOn)
        XCTAssertFalse(ShowController.Mode.backdrop.keepsCameraOn)
        XCTAssertEqual(ShowController.Mode.record.monitorModes.first, .script)
    }
}

final class FinishOnStarDefaultTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "FinishOnStarDefaultTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testNewInstallsDontFinishOnStar() {
        XCTAssertFalse(ScriptLibrary.loadAutoFinish(defaults()))
    }

    func testExistingOnIsTurnedOffOnceThenRespected() {
        let d = defaults()
        d.set(true, forKey: "autoFinish")
        XCTAssertFalse(ScriptLibrary.loadAutoFinish(d), "0.20.1 moves everyone to off once")
        d.set(true, forKey: "autoFinish")  // turned back on in Settings
        XCTAssertTrue(ScriptLibrary.loadAutoFinish(d), "after the move, the person's choice stands")
    }
}
