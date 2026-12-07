import XCTest
@testable import StageView

// StageView 0.17, UI cleanup phase 1: one prompter (the see-through prompter screen), the
// settings that moved with it, the remote's actions and defaults, the toolbar's screens chip
// and the app's words.

final class SeeThroughLogicTests: XCTestCase {
    func testDimmingClamping() {
        XCTAssertEqual(SeeThroughLogic.clamp(-0.2), 0)
        XCTAssertEqual(SeeThroughLogic.clamp(1.7), 1)
        XCTAssertEqual(SeeThroughLogic.clamp(0.35), 0.35)
        XCTAssertEqual(SeeThroughLogic.clamp(.nan), SeeThroughLogic.defaultDimming)
        XCTAssertEqual(SeeThroughLogic.dimming(fromPercent: "35"), 0.35)
        XCTAssertEqual(SeeThroughLogic.dimming(fromPercent: " 80% "), 0.8)
        XCTAssertEqual(SeeThroughLogic.dimming(fromPercent: "250"), 1)
        XCTAssertEqual(SeeThroughLogic.dimming(fromPercent: "-5"), 0)
        XCTAssertNil(SeeThroughLogic.dimming(fromPercent: "dark"))
        XCTAssertNil(SeeThroughLogic.dimming(fromPercent: nil))
    }

    func testScreenStyleByDimming() {
        // 100%: exactly as before, whatever the other settings say.
        XCTAssertEqual(SeeThroughLogic.screenStyle(dimming: 1, clickThrough: true, hideFromSharing: true),
                       ScreenPrompterStyle(opaque: true, floatingLevel: false, ignoresMouse: false, hiddenFromSharing: false))
        XCTAssertEqual(SeeThroughLogic.screenStyle(dimming: 0.6, clickThrough: false, hideFromSharing: true),
                       ScreenPrompterStyle(opaque: false, floatingLevel: true, ignoresMouse: false, hiddenFromSharing: true))
        XCTAssertEqual(SeeThroughLogic.screenStyle(dimming: 0, clickThrough: true, hideFromSharing: false),
                       ScreenPrompterStyle(opaque: false, floatingLevel: true, ignoresMouse: true, hiddenFromSharing: false))
        XCTAssertTrue(SeeThroughLogic.screenStyle(dimming: 7, clickThrough: true, hideFromSharing: true).opaque)
        XCTAssertTrue(SeeThroughLogic.seeThrough(dimming: 0.99))
        XCTAssertFalse(SeeThroughLogic.seeThrough(dimming: 1))
    }

    func testClickThroughAndTheWayBack() {
        XCTAssertFalse(SeeThroughLogic.offersClickThroughToggle(dimming: 1, clickThrough: false))
        XCTAssertTrue(SeeThroughLogic.offersClickThroughToggle(dimming: 0.5, clickThrough: false))
        // Never hidden while it's on.
        XCTAssertTrue(SeeThroughLogic.offersClickThroughToggle(dimming: 1, clickThrough: true))
        // ⌃⌘T is there while a see-through prompter screen is up.
        XCTAssertTrue(SeeThroughLogic.needsShortcut(prompterShown: true, dimming: 0.5))
        XCTAssertFalse(SeeThroughLogic.needsShortcut(prompterShown: true, dimming: 1))
        XCTAssertFalse(SeeThroughLogic.needsShortcut(prompterShown: false, dimming: 0))
        XCTAssertTrue(SeeThroughLogic.clickThroughHint.contains(SeeThroughLogic.shortcutLabel))
        XCTAssertEqual(SeeThroughLogic.shortcutLabel, "⌃⌘T")
    }

    func testThePrompterStepsAsideWhileMirrored() {
        XCTAssertTrue(SeeThroughLogic.showsPrompter(prompterOn: true, screenAvailable: true, mirrored: false))
        XCTAssertFalse(SeeThroughLogic.showsPrompter(prompterOn: true, screenAvailable: true, mirrored: true))
        XCTAssertFalse(SeeThroughLogic.showsPrompter(prompterOn: false, screenAvailable: true, mirrored: false))
        XCTAssertFalse(SeeThroughLogic.showsPrompter(prompterOn: true, screenAvailable: false, mirrored: false))
    }

    func testSwitchRequests() {
        XCTAssertTrue(SwitchRequest.toggle.apply(to: false))
        XCTAssertFalse(SwitchRequest.off.apply(to: true))
        XCTAssertTrue(SwitchRequest.on.apply(to: true))
    }
}

final class RemotePrompterActionTests: XCTestCase {
    private func parse(_ action: String, state: String? = nil, value: String? = nil, target: String? = nil) -> PrompterCommand? {
        SeeThroughLogic.command(action: action, state: state, value: value, target: target)
    }

    func testKeptActionsAreUnchanged() {
        XCTAssertEqual(parse("prompter-clickthrough", state: "on"), .clickThrough(.on))
        XCTAssertEqual(parse("prompter-clickthrough", state: "OFF"), .clickThrough(.off))
        XCTAssertEqual(parse("prompter-clickthrough"), .clickThrough(.toggle))
        XCTAssertEqual(parse("prompter-clickthrough", state: "sideways"), .clickThrough(.toggle))
        XCTAssertEqual(parse("prompter-opacity", value: "50"), .dimming(0.5))
        XCTAssertEqual(parse("prompter-opacity", value: "50.0"), .dimming(0.5))
        XCTAssertEqual(parse("prompter-opacity", value: "140"), .dimming(1))
        XCTAssertEqual(parse("prompter-opacity", value: "40", target: "screen"), .dimming(0.4))
        XCTAssertEqual(parse("prompter-opacity", value: "40", target: "Screen"), .dimming(0.4))
        // Without a number there's nothing to apply (the remote says why).
        XCTAssertNil(parse("prompter-opacity"))
        XCTAssertNil(parse("prompter"))
        XCTAssertNil(parse("mirror", state: "on"))
    }

    func testFloatingTargetIsAcceptedAndIgnored() {
        guard case .ignored(let reason) = parse("prompter-opacity", value: "40", target: "floating") else {
            return XCTFail("target=floating should be accepted and ignored")
        }
        XCTAssertTrue(reason.contains("target=screen"))
        XCTAssertEqual(parse("prompter-opacity", value: "40", target: "Floating").map { if case .ignored = $0 { true } else { false } }, true)
        // Ignoring changes nothing.
        let settings = SeeThroughPrompter(defaults: TestDefaults.fresh("ignored"))
        settings.apply(.ignored("x"))
        XCTAssertEqual(settings.dimming, 1)
    }

    func testRemovedActionIsRejected() {
        // prompter-window drove the floating prompter, which never shipped and is gone.
        XCTAssertNil(parse("prompter-window"))
        XCTAssertNil(parse("prompter-window", state: nil, value: nil, target: "floating"))
        XCTAssertFalse(RemoteServer.actions.contains("prompter-window"))
    }

    func testEveryKeptActionNameIsStillUnderstood() {
        // The remote's API names: Stream Deck keys depend on them.
        let kept: Set<String> = [
            "go", "live", "next", "prev", "blackout", "text", "overlay", "record", "clear", "play", "restart",
            "prompter", "prompter-restart", "prompter-screen", "script-next", "script-prev", "faster", "slower",
            "best", "finish-all", "finish-approve", "slide-next", "slide-prev", "grid", "center-lines", "centering",
            "look", "look-off", "mirror", "prompter-clickthrough", "prompter-opacity", "record-pause",
            // 0.18: web overlays (overlay with a name is a web overlay; without, the lower third).
            "overlays",
        ]
        XCTAssertEqual(RemoteServer.actions, kept)
        XCTAssertEqual(RemoteServer.port, 8686)
    }

    func testStreamDeckLinksOnlyUseKnownActions() {
        let links = StreamDeckCatalog.groups.flatMap(\.links)
        XCTAssertFalse(links.isEmpty)
        for link in links {
            let name = String(link.action.split(separator: "&").first ?? "")
            XCTAssertTrue(RemoteServer.actions.contains(name), "\(link.title) uses \(name)")
            XCTAssertFalse(link.title.localizedCaseInsensitiveContains("floating"), link.title)
        }
        XCTAssertEqual(Set(links.map(\.action)).count, links.count, "no duplicate links")
        XCTAssertEqual(StreamDeckCatalog.url("go", token: "abc"), "http://127.0.0.1:8686/api/command?k=abc&action=go")
    }
}

final class SeeThroughPrompterSettingsTests: XCTestCase {
    func testDefaults() {
        let settings = SeeThroughPrompter(defaults: TestDefaults.fresh("defaults"))
        XCTAssertEqual(settings.dimming, 1)
        XCTAssertTrue(settings.hideFromSharing)
        XCTAssertFalse(settings.clickThrough)
        XCTAssertFalse(settings.seeThrough)
    }

    func testClickThroughFollowsTheDimming() {
        let settings = SeeThroughPrompter(defaults: TestDefaults.fresh("clickthrough"))
        var layoutChanges = 0
        settings.onLayoutChange = { layoutChanges += 1 }
        settings.dimming = 0.5
        XCTAssertEqual(layoutChanges, 1)
        settings.dimming = 0.4
        XCTAssertEqual(layoutChanges, 1, "slider steps don't rebuild the window")
        settings.clickThrough = true
        XCTAssertEqual(settings.hint, SeeThroughLogic.clickThroughHint)
        // Back to solid: click-through turns off, so the prompter screen is clickable as before.
        settings.dimming = 1
        XCTAssertFalse(settings.clickThrough)
        XCTAssertNil(settings.hint)
    }

    func testChoicesAreRemembered() {
        let defaults = TestDefaults.fresh("remembered")
        let settings = SeeThroughPrompter(defaults: defaults)
        settings.dimming = 0.3
        settings.hideFromSharing = false
        settings.clickThrough = true
        let again = SeeThroughPrompter(defaults: defaults)
        XCTAssertEqual(again.dimmingPercent, 30)
        XCTAssertFalse(again.hideFromSharing)
        // Click-through always starts off, so the prompter can't come back unclickable.
        XCTAssertFalse(again.clickThrough)
        settings.dimming = 3
        XCTAssertEqual(settings.dimming, 1)
        defaults.set(-3.0, forKey: SeeThroughPrompter.dimmingKey)
        XCTAssertEqual(SeeThroughPrompter(defaults: defaults).dimming, 0)
    }

    func testCommands() {
        let settings = SeeThroughPrompter(defaults: TestDefaults.fresh("commands"))
        settings.apply(.dimming(0.6))
        XCTAssertEqual(settings.dimmingPercent, 60)
        settings.apply(.clickThrough(.toggle))
        XCTAssertTrue(settings.clickThrough)
        settings.apply(.clickThrough(.off))
        XCTAssertFalse(settings.clickThrough)
    }
}

final class PrompterSettingsMigrationTests: XCTestCase {
    func testPrompterScreenValuesAreKeptAndFloatingOnesDropped() {
        let defaults = TestDefaults.fresh("migration")
        // A 0.16 user who also ran the floating prompter build.
        defaults.set(true, forKey: "prompterFlip")
        defaults.set(false, forKey: "prompterSelfView")
        defaults.set(0.4, forKey: "prompterScreenOpacity")
        defaults.set("floating", forKey: "prompterOutput")
        defaults.set(0.35, forKey: "floatingPrompterOpacity")
        defaults.set(false, forKey: "floatingPrompterFlip")
        defaults.set(true, forKey: "floatingPrompterSelfView")
        defaults.set(true, forKey: "floatingPrompterCompact")
        defaults.set(["laptop": "{{0, 0}, {900, 260}}"], forKey: "floatingPrompterFrames")
        defaults.set(false, forKey: "floatingPrompterHideFromSharing")

        let settings = SeeThroughPrompter(defaults: defaults)
        // The one Background slider is the prompter screen's.
        XCTAssertEqual(settings.dimming, 0.4)
        // Hide from screen sharing was shared, so it carries over.
        XCTAssertFalse(settings.hideFromSharing)
        XCTAssertEqual(defaults.object(forKey: SeeThroughPrompter.sharingKey) as? Bool, false)
        // Flip and self-view: the prompter screen's own keys, untouched.
        XCTAssertEqual(defaults.object(forKey: "prompterFlip") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "prompterSelfView") as? Bool, false)
        for key in PrompterSettingsMigration.droppedKeys + [PrompterSettingsMigration.oldSharingKey] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }

    func testMigrationRunsOnceAndNeverOverwrites() {
        let defaults = TestDefaults.fresh("migration-again")
        defaults.set(true, forKey: SeeThroughPrompter.sharingKey)
        defaults.set(false, forKey: PrompterSettingsMigration.oldSharingKey)
        PrompterSettingsMigration.run(defaults)
        XCTAssertEqual(defaults.object(forKey: SeeThroughPrompter.sharingKey) as? Bool, true)
        PrompterSettingsMigration.run(defaults)
        XCTAssertEqual(SeeThroughPrompter(defaults: defaults).hideFromSharing, true)
    }

    func testA016UserWithoutTheFloatingBuildKeepsEverything() {
        let defaults = TestDefaults.fresh("migration-016")
        defaults.set(true, forKey: "prompterFlip")
        let settings = SeeThroughPrompter(defaults: defaults)
        XCTAssertEqual(settings.dimming, 1, "solid black, as before")
        XCTAssertTrue(settings.hideFromSharing)
        XCTAssertEqual(defaults.object(forKey: "prompterFlip") as? Bool, true)
    }
}

final class RemoteDefaultTests: XCTestCase {
    func testNewInstallStartsWithTheRemoteOff() {
        let defaults = TestDefaults.fresh("remote-new")
        XCTAssertFalse(RemoteServer.initialEnabled(defaults: defaults))
        // Written down, so making the key afterwards doesn't turn it on next launch.
        defaults.set("abcdefghjkmn", forKey: RemoteServer.tokenKey)
        XCTAssertFalse(RemoteServer.initialEnabled(defaults: defaults))
    }

    func testExistingInstallKeepsTheRemoteOn() {
        // Launched before (it has a key) and never switched the remote: it was on, and stays on.
        let defaults = TestDefaults.fresh("remote-existing")
        defaults.set("abcdefghjkmn", forKey: RemoteServer.tokenKey)
        XCTAssertTrue(RemoteServer.initialEnabled(defaults: defaults))
        XCTAssertEqual(defaults.object(forKey: RemoteServer.enabledKey) as? Bool, true)
    }

    func testStoredChoiceWins() {
        let off = TestDefaults.fresh("remote-off")
        off.set("abcdefghjkmn", forKey: RemoteServer.tokenKey)
        off.set(false, forKey: RemoteServer.enabledKey)
        XCTAssertFalse(RemoteServer.initialEnabled(defaults: off))
        let on = TestDefaults.fresh("remote-on")
        on.set(true, forKey: RemoteServer.enabledKey)
        XCTAssertTrue(RemoteServer.initialEnabled(defaults: on))
    }
}

final class ScreensChipTests: XCTestCase {
    func testTitle() {
        XCTAssertEqual(ScreensChip.title(backdrop: .on("SAMSUNG"), prompter: .shown), "Backdrop: SAMSUNG · Prompter: On")
        XCTAssertEqual(ScreensChip.title(backdrop: .off, prompter: .none), "Backdrop: Off · Prompter: None")
        XCTAssertEqual(ScreensChip.title(backdrop: .waiting, prompter: .mirrored), "Backdrop: Waiting · Prompter: Mirrored")
        XCTAssertEqual(ScreensChip.title(backdrop: .on("A Very Long Television Name"), prompter: .hidden),
                       "Backdrop: A Very Long Telev… · Prompter: Off")
    }

    func testMenuIsFlat() {
        // Entries are buttons, toggles and dividers: there is no entry kind for a submenu.
        let full = ScreensChip.entries(canTogglePrompter: true, prompterOn: true, offersClickThrough: true, clickThrough: true)
        XCTAssertEqual(full, [
            .button(.togglePrompter, "Hide Prompter"),
            .toggle(.clickThrough, "Prompter Click-Through (⌃⌘T)", isOn: true),
            .divider,
            .button(.screenSettings, "Screen Settings…"),
            .button(.prompterSettings, "Prompter Settings…"),
        ])
        let bare = ScreensChip.entries(canTogglePrompter: false, prompterOn: false, offersClickThrough: false, clickThrough: false)
        XCTAssertEqual(bare, [.button(.screenSettings, "Screen Settings…"), .button(.prompterSettings, "Prompter Settings…")])
        let off = ScreensChip.entries(canTogglePrompter: true, prompterOn: false, offersClickThrough: false, clickThrough: false)
        XCTAssertEqual(off.first, .button(.togglePrompter, "Show Prompter"))
    }

    func testSettingsTabs() {
        XCTAssertEqual(ShowController.SettingsTab(argument: "prompter"), .prompter)
        // -openSettings recording and the like still work; finishing is part of Recording now.
        for tab in ["screens", "camera", "overlays", "recording", "finishing", "remote", "podglue"] {
            XCTAssertNotNil(ShowController.SettingsTab(argument: tab), tab)
        }
    }
}

/// The app's words (glossary): old names don't come back in what people read.
final class GlossaryTests: XCTestCase {
    /// Phrases replaced in 0.17, with what's used instead.
    static let retired: [String: String] = [
        "Output Window": "Turn Backdrop Off",
        "Blackout Output": "Blackout",
        "Clear Output": "Clear Backdrop",
        "Clear output": "Clear",
        "Unblank": "Blackout (a toggle)",
        "Share in Zoom": "Slides Window",
        "Slides Window for Zoom": "Slides Window",
        "Text overlay": "Lower third",
        "Text On": "Lower Third",
        "Show Text": "Show Lower Third",
        "Hide Text": "Hide Lower Third",
        "Show text": "Show",
        "No Media": "No Backgrounds",
        "Add Media": "Add Backgrounds",
        "<h2>Media": "Backgrounds",
        "Floating Window": "(removed)",
        "Floating Prompter": "(removed)",
        "Floating prompter": "(removed)",
        "Floating window": "(removed)",
        "Teleprompter": "Prompter",
        "on the TV": "on the backdrop",
        "Enhance camera": "Apply a look",
        "Prompter Screen Background": "Dimming",
        "Turn Prompter": "Show/Hide Prompter",
        "Flip everything": "Flip for prompter glass",
        // 0.17, phase 2.
        "Apply a look": "Look: Off",
        "Show the backdrop window": "Screen: None",
        "Backdrop Window": "Turn Backdrop Off",
        "Signal Settings": "Camera Settings",
        "Look off\"": "Look: Off",
        "◀ Prev<": "◀ Background",
        "Next ▶<": "Background ▶",
        // 0.18: one name for browser-source pages on the camera or backdrop.
        "Browser overlay": "Web overlay",
        "Browser Overlay": "Web Overlay",
        "HTML overlay": "Web overlay",
        "HTML Overlay": "Web Overlay",
        "Browser Source Overlay": "Web Overlay",
    ]

    func testRetiredNamesAreGoneFromTheApp() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/StageView")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10)
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (number, line) in lines.enumerated() {
                // Comments may describe history; only code and text count.
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                for (old, new) in Self.retired where line.contains(old) {
                    XCTFail("\(file.lastPathComponent):\(number + 1) says \"\(old)\"; the app says \"\(new)\"")
                }
            }
        }
    }
}

enum TestDefaults {
    static func fresh(_ name: String) -> UserDefaults {
        let suite = "StageViewTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
