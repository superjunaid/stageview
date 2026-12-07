import AppKit
import Carbon.HIToolbox
import SwiftUI

// The prompter screen can be see-through: lower its Dimming and a Zoom window placed on that
// screen shows behind the script. Click-through (⌃⌘T) and hiding from screen sharing go with it.
// At 100% the prompter screen is the solid black prompter it always was.

// MARK: - Logic (pure, tested)

/// on, off or toggle, for switches driven from the remote.
enum SwitchRequest: String {
    case on, off, toggle

    func apply(to current: Bool) -> Bool {
        switch self {
        case .on: true
        case .off: false
        case .toggle: !current
        }
    }
}

/// A prompter command from the phone remote or a Stream Deck key.
enum PrompterCommand: Equatable {
    case clickThrough(SwitchRequest)
    /// 0-1 for the prompter screen (1 is solid black).
    case dimming(Double)
    /// Understood, but there's nothing to do (prompter-opacity with target=floating, from
    /// before the floating prompter was dropped).
    case ignored(String)
}

/// How the full-screen prompter window is set up.
struct ScreenPrompterStyle: Equatable {
    /// Opaque black, above the menu bar: the prompter screen as it always was (100%).
    var opaque: Bool
    /// Floating level instead of above the menu bar, so it sits over Zoom on that screen.
    var floatingLevel: Bool
    /// Clicks go to the window behind (only when see-through).
    var ignoresMouse: Bool
    /// Hidden from screen sharing (only when see-through; at 100% nothing changes).
    var hiddenFromSharing: Bool
}

enum SeeThroughLogic {
    /// The prompter screen stays solid black unless its dimming is lowered.
    static let defaultDimming = 1.0
    /// ⌃⌘T: free in StageView (⌃⌘M is mirroring, ⌃⌘P the prompter, ⇧⌘P the Prompter window)
    /// and not a standard macOS shortcut. Works from any app while a see-through prompter is up.
    static let shortcutLabel = "⌃⌘T"
    static let clickThroughHint = "Click-through is on: clicks go to what's behind the prompter. Press \(shortcutLabel) or use the StageView menu bar icon to turn it off."

    static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return defaultDimming }
        return min(max(value, 0), 1)
    }

    /// A remote value of 0-100 (percent), clamped. Nil when it isn't a number.
    static func dimming(fromPercent text: String?) -> Double? {
        guard let text, let number = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")),
              number.isFinite else { return nil }
        return clamp(number / 100)
    }

    /// See-through below 100%. At 100% the prompter screen is exactly as before.
    static func seeThrough(dimming: Double) -> Bool { clamp(dimming) < 1 }

    static func screenStyle(dimming: Double, clickThrough: Bool, hideFromSharing: Bool) -> ScreenPrompterStyle {
        guard seeThrough(dimming: dimming) else {
            return ScreenPrompterStyle(opaque: true, floatingLevel: false, ignoresMouse: false, hiddenFromSharing: false)
        }
        return ScreenPrompterStyle(opaque: false, floatingLevel: true, ignoresMouse: clickThrough, hiddenFromSharing: hideFromSharing)
    }

    /// The way back from click-through (menu bar, Show menu, toolbar) is offered whenever the
    /// prompter is see-through, and never hidden while click-through is on.
    static func offersClickThroughToggle(dimming: Double, clickThrough: Bool) -> Bool {
        seeThrough(dimming: dimming) || clickThrough
    }

    /// ⌃⌘T is registered while a see-through prompter screen is up.
    static func needsShortcut(prompterShown: Bool, dimming: Double) -> Bool {
        prompterShown && seeThrough(dimming: dimming)
    }

    /// Whether the full-screen prompter goes up: chosen, on, a screen for it, and not mirrored
    /// (it steps aside while its screen mirrors the main screen; prompterOn is kept).
    static func showsPrompter(prompterOn: Bool, screenAvailable: Bool, mirrored: Bool) -> Bool {
        MirrorLogic.showsPrompterWindow(prompterOn: prompterOn, screenAvailable: screenAvailable, mirrored: mirrored)
    }

    /// prompter-clickthrough and prompter-opacity, or nil for other actions. prompter-opacity
    /// takes target=screen (or no target); target=floating is accepted and ignored.
    static func command(action: String, state: String?, value: String?, target: String? = nil) -> PrompterCommand? {
        switch action {
        case "prompter-clickthrough":
            return .clickThrough(state.flatMap { SwitchRequest(rawValue: $0.lowercased()) } ?? .toggle)
        case "prompter-opacity":
            if target?.lowercased() == "floating" {
                return .ignored("The floating prompter was removed in StageView 0.17. Use target=screen.")
            }
            return dimming(fromPercent: value).map(PrompterCommand.dimming)
        default:
            return nil
        }
    }
}

// MARK: - Settings

/// The see-through prompter screen's settings, remembered between launches (except
/// click-through, which always starts off so the prompter can never come back unclickable).
final class SeeThroughPrompter: ObservableObject {
    /// The same key as before 0.17, so the prompter screen keeps its value.
    static let dimmingKey = "prompterScreenOpacity"
    static let sharingKey = "prompterHideFromSharing"

    /// Called when something that changes the window (not just its contents) changes.
    var onLayoutChange: () -> Void = {}

    /// The prompter screen's dimming, 0-1. 1 (the default, also for existing setups) is the
    /// solid black prompter screen as it always was.
    @Published var dimming: Double {
        didSet {
            // Assigning inside didSet doesn't call didSet again.
            let clamped = SeeThroughLogic.clamp(dimming)
            if clamped != dimming { dimming = clamped }
            defaults.set(dimming, forKey: Self.dimmingKey)
            if !seeThrough { clickThrough = false }
            // The window only changes when it turns see-through or solid, not on every slider step.
            if SeeThroughLogic.seeThrough(dimming: oldValue) != seeThrough { onLayoutChange() }
        }
    }
    @Published var hideFromSharing: Bool {
        didSet {
            defaults.set(hideFromSharing, forKey: Self.sharingKey)
            onLayoutChange()
        }
    }
    @Published var clickThrough = false {
        didSet {
            guard clickThrough != oldValue else { return }
            showHint(clickThrough ? SeeThroughLogic.clickThroughHint : nil)
            onLayoutChange()
        }
    }
    /// A short note shown on the prompter (when click-through turns on).
    @Published private(set) var hint: String?

    private let defaults: UserDefaults
    private var hintWork: DispatchWorkItem?

    init(defaults: UserDefaults = .standard) {
        PrompterSettingsMigration.run(defaults)
        self.defaults = defaults
        dimming = SeeThroughLogic.clamp(defaults.object(forKey: Self.dimmingKey) as? Double ?? SeeThroughLogic.defaultDimming)
        hideFromSharing = defaults.object(forKey: Self.sharingKey) as? Bool ?? true
    }

    var dimmingPercent: Int { Int((dimming * 100).rounded()) }
    var seeThrough: Bool { SeeThroughLogic.seeThrough(dimming: dimming) }
    var offersClickThroughToggle: Bool { SeeThroughLogic.offersClickThroughToggle(dimming: dimming, clickThrough: clickThrough) }

    func apply(_ command: PrompterCommand) {
        switch command {
        case .clickThrough(let request): clickThrough = request.apply(to: clickThrough)
        case .dimming(let value): dimming = value
        case .ignored: break
        }
    }

    private func showHint(_ text: String?) {
        hintWork?.cancel()
        hint = text
        guard text != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.hint = nil }
        hintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }
}

/// 0.17 dropped the floating prompter window, so the prompter has one set of settings again.
/// The prompter screen's own values (prompterFlip, prompterSelfView, prompterScreenOpacity)
/// were already stored under their own keys and stay as they are. Hide from screen sharing was
/// shared by both, so it moves to a prompter key; the floating window's own keys are dropped.
enum PrompterSettingsMigration {
    static let oldSharingKey = "floatingPrompterHideFromSharing"
    /// Only the floating window used these.
    static let droppedKeys = ["prompterOutput", "floatingPrompterOpacity", "floatingPrompterFlip",
                              "floatingPrompterSelfView", "floatingPrompterCompact", "floatingPrompterFrames"]

    static func run(_ defaults: UserDefaults) {
        if defaults.object(forKey: SeeThroughPrompter.sharingKey) == nil,
           let shared = defaults.object(forKey: oldSharingKey) as? Bool {
            defaults.set(shared, forKey: SeeThroughPrompter.sharingKey)
        }
        defaults.removeObject(forKey: oldSharingKey)
        droppedKeys.forEach(defaults.removeObject(forKey:))
    }
}

// MARK: - ⌃⌘T

extension GlobalHotKey {
    /// ⌃⌘T, click-through on and off.
    static func clickThrough(_ action: @escaping () -> Void) -> GlobalHotKey {
        GlobalHotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(cmdKey | controlKey), action: action)
    }

    /// ⌃⌘P, the prompter screen on and off, from any app.
    static func prompterToggle(_ action: @escaping () -> Void) -> GlobalHotKey {
        GlobalHotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | controlKey), action: action)
    }
}

/// A system-wide shortcut (no Accessibility permission needed), so click-through can be turned
/// off while Zoom or any other app is in front.
final class GlobalHotKey {
    private let keyCode: UInt32
    private let modifiers: UInt32
    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private static var nextID: UInt32 = 1
    private let id: UInt32

    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.action = action
        id = Self.nextID
        Self.nextID += 1
    }

    deinit { unregister() }

    func register() {
        guard hotKey == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var pressed = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
            guard pressed.id == hotKey.id else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { hotKey.action() }
            return noErr
        }, 1, &spec, context, &handler)
        let hotKeyID = EventHotKeyID(signature: OSType(0x5356_5054), id: id) // "SVPT"
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKey)
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }
}

// MARK: - Controls

/// The prompter's live switches, as plain items for menus (Show menu, menu bar, toolbar). No
/// submenus: nested menus inside toolbar menus can ignore clicks.
struct PrompterMenuItems: View {
    @ObservedObject var show: ShowController
    @ObservedObject var settings: SeeThroughPrompter
    /// Adds the shortcuts (Show menu; ⌃⌘T also works from any app while see-through).
    var withShortcuts = false

    var body: some View {
        if show.canTogglePrompter || withShortcuts {
            // ⌃⌘P is a system-wide shortcut (GlobalHotKey), so it's shown as a hint, not bound here.
            Button(withShortcuts ? "\(show.prompterToggleTitle)  (⌃⌘P)" : show.prompterToggleTitle) { show.prompterOn.toggle() }
                .disabled(!show.canTogglePrompter)
        }
        if settings.offersClickThroughToggle {
            let clickThrough = Toggle("Prompter Click-Through", isOn: $settings.clickThrough)
            if withShortcuts {
                clickThrough.keyboardShortcut("t", modifiers: [.command, .control])
            } else {
                clickThrough
            }
        }
    }
}
