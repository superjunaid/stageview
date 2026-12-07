import AppKit
import SwiftUI
import CoreGraphics

// One-click mirroring of the main screen onto the prompter screen (for seeing a Zoom call in
// the prompter glass), and back. Only the prompter display's mirror setting is ever changed;
// the TV/backdrop display is never touched. Changes are made for this login session only, so
// a logout or restart always brings back separate screens.

// MARK: - Displays as CoreGraphics sees them

/// A display, online even while it's mirrored (mirrored displays drop out of NSScreen.screens).
struct DisplayInfo: Equatable {
    var id: CGDirectDisplayID
    var identity: DisplayIdentity
    var isMain: Bool
    /// The display this one mirrors, or nil.
    var mirrors: CGDirectDisplayID?
}

/// What stays the same for a monitor across restarts and reconnects (display IDs can change).
struct DisplayIdentity: Codable, Equatable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
}

/// The CoreGraphics calls, behind a protocol so the logic can be tested without real displays.
protocol DisplayConfigurator {
    func onlineDisplays() -> [DisplayInfo]
    /// Makes `display` mirror `master`, or stops it mirroring when `master` is nil. True on success.
    func setMirror(_ display: CGDirectDisplayID, of master: CGDirectDisplayID?) -> Bool
}

struct CoreGraphicsDisplays: DisplayConfigurator {
    static func identity(of id: CGDirectDisplayID) -> DisplayIdentity {
        DisplayIdentity(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id))
    }

    func onlineDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        return ids.prefix(Int(count)).map { id in
            let mirrors = CGDisplayMirrorsDisplay(id)
            return DisplayInfo(id: id, identity: Self.identity(of: id), isMain: id == main,
                               mirrors: mirrors == kCGNullDirectDisplay ? nil : mirrors)
        }
    }

    func setMirror(_ display: CGDirectDisplayID, of master: CGDirectDisplayID?) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(config, display, master ?? kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        // For this login session only: logging out or restarting always gives separate screens.
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }
}

// MARK: - Logic (pure, tested)

/// Where mirroring stands, and whether the control can be used.
struct MirrorStatus: Equatable {
    var master: CGDirectDisplayID?
    var target: CGDirectDisplayID?
    var isMirrored = false
    /// Why the control is disabled, in plain words; nil when it can be used.
    var disabledReason: String?

    var canToggle: Bool { disabledReason == nil }
}

enum MirrorRequest: String {
    case on, off, toggle
}

/// What to do with a request to change mirroring.
enum MirrorDecision: Equatable {
    case nothing
    case proceed(on: Bool)
    case confirm(on: Bool, message: String)
    case refuse(String)
}

enum MirrorLogic {
    static let pickPrompter = "Pick a prompter screen first"
    static let prompterMissing = "The prompter screen isn't connected"
    static let prompterIsMain = "The prompter screen is the main screen"
    static let prompterIsBackdrop = "The prompter screen is showing the backdrop"
    static let mainIsBackdrop = "The main screen is showing the backdrop"
    static let mirroredElsewhere = "The prompter screen mirrors another screen (System Settings → Displays)"
    static let recordingWarning = "Screens will blink for a moment while macOS switches. The recording itself isn't affected."
    static let remoteWhileRecording = "Mirroring can't change from the remote while recording. Stop the recording, or change it on the Mac."

    /// Finds the prompter display among the online ones: by its identity, preferring the
    /// display ID it last had when two identical monitors match.
    static func prompterDisplay(in displays: [DisplayInfo], identity: DisplayIdentity?,
                                lastID: CGDirectDisplayID?) -> DisplayInfo? {
        if let lastID, let match = displays.first(where: { $0.id == lastID && (identity == nil || $0.identity == identity) }) {
            return match
        }
        guard let identity else { return nil }
        return displays.first { $0.identity == identity }
    }

    /// The master is the main screen (the one with the menu bar); the target is the prompter.
    static func status(displays: [DisplayInfo], prompterChosen: Bool, prompterIdentity: DisplayIdentity?,
                       prompterLastID: CGDirectDisplayID?, backdropID: CGDirectDisplayID?) -> MirrorStatus {
        let master = displays.first(where: \.isMain)?.id
        guard prompterChosen else { return MirrorStatus(master: master, disabledReason: pickPrompter) }
        guard let target = prompterDisplay(in: displays, identity: prompterIdentity, lastID: prompterLastID) else {
            return MirrorStatus(master: master, disabledReason: prompterMissing)
        }
        var status = MirrorStatus(master: master, target: target.id)
        status.isMirrored = master != nil && target.mirrors == master
        if status.isMirrored {
            // Always allowed to turn it back off.
            return status
        }
        if target.id == master {
            status.disabledReason = prompterIsMain
        } else if target.id == backdropID {
            status.disabledReason = prompterIsBackdrop
        } else if master != nil, master == backdropID {
            status.disabledReason = mainIsBackdrop
        } else if target.mirrors != nil {
            status.disabledReason = mirroredElsewhere
        } else if master == nil {
            status.disabledReason = prompterMissing
        }
        return status
    }

    /// Whether to go ahead, ask first (a recording is running), or refuse (the remote while recording).
    static func decide(_ request: MirrorRequest, status: MirrorStatus, recording: Bool, fromRemote: Bool) -> MirrorDecision {
        let on: Bool
        switch request {
        case .on: on = true
        case .off: on = false
        case .toggle: on = !status.isMirrored
        }
        guard on != status.isMirrored else { return .nothing }
        if let reason = status.disabledReason { return .refuse(reason) }
        guard recording else { return .proceed(on: on) }
        return fromRemote ? .refuse(remoteWhileRecording) : .confirm(on: on, message: recordingWarning)
    }

    /// The prompter window is drawn only when it's on, its screen is there, and that screen isn't
    /// mirroring the main screen. `prompterOn` itself is never changed by mirroring.
    static func showsPrompterWindow(prompterOn: Bool, screenAvailable: Bool, mirrored: Bool) -> Bool {
        prompterOn && screenAvailable && !mirrored
    }
}

// MARK: - The control (main thread)

/// The mirror switch's state, kept in step with what macOS is really doing (including mirroring
/// set in System Settings). Main thread only.
final class DisplayMirror: ObservableObject {
    static let identityKey = "prompterDisplayIdentity"
    static let lastIDKey = "prompterDisplayLastID"
    static let helpText = "Mirroring shows the main screen unflipped, so through prompter glass its text reads reversed unless the prompter monitor flips the picture itself. macOS may lower the main screen's resolution to match while mirrored."

    @Published private(set) var status = MirrorStatus(disabledReason: MirrorLogic.pickPrompter)
    /// Set when a change didn't take.
    @Published private(set) var lastError: String?

    private let displays: DisplayConfigurator
    private let defaults: UserDefaults
    private var prompterChosen = false
    private var backdropID: CGDirectDisplayID?

    init(displays: DisplayConfigurator = CoreGraphicsDisplays(), defaults: UserDefaults = .standard) {
        self.displays = displays
        self.defaults = defaults
    }

    var isMirrored: Bool { status.isMirrored }

    private var identity: DisplayIdentity? {
        get { defaults.data(forKey: Self.identityKey).flatMap { try? JSONDecoder().decode(DisplayIdentity.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.identityKey) }
    }

    private var lastID: CGDirectDisplayID? {
        get { (defaults.object(forKey: Self.lastIDKey) as? NSNumber).map { CGDirectDisplayID($0.uint32Value) } }
        set { defaults.set(newValue.map { NSNumber(value: $0) }, forKey: Self.lastIDKey) }
    }

    /// Re-reads the displays. `prompterScreenID` is the prompter's display while it's visible as
    /// its own screen (it drops out of NSScreen.screens while mirrored, so its identity is kept).
    func refresh(prompterChosen: Bool, prompterScreenID: CGDirectDisplayID?, backdropID: CGDirectDisplayID?,
                 identityOf: (CGDirectDisplayID) -> DisplayIdentity = CoreGraphicsDisplays.identity(of:)) {
        self.prompterChosen = prompterChosen
        self.backdropID = backdropID
        if let prompterScreenID {
            identity = identityOf(prompterScreenID)
            lastID = prompterScreenID
        }
        let next = MirrorLogic.status(displays: displays.onlineDisplays(), prompterChosen: prompterChosen,
                                      prompterIdentity: prompterChosen ? identity : nil, prompterLastID: lastID,
                                      backdropID: backdropID)
        if next != status { status = next }
    }

    /// Re-reads with the last known screens (after a change, or a failed one).
    func reread() {
        let next = MirrorLogic.status(displays: displays.onlineDisplays(), prompterChosen: prompterChosen,
                                      prompterIdentity: prompterChosen ? identity : nil, prompterLastID: lastID,
                                      backdropID: backdropID)
        if next != status { status = next }
    }

    /// Mirrors or unmirrors the prompter display. Only call after `MirrorLogic.decide` said so.
    @discardableResult
    func apply(on: Bool) -> Bool {
        guard let target = status.target, let master = status.master else { return false }
        let ok = displays.setMirror(target, of: on ? master : nil)
        lastError = ok ? nil : (on ? "macOS didn't mirror the screens." : "macOS didn't separate the screens.")
        reread()
        return ok
    }
}

// MARK: - Controls

extension ShowController {
    /// From a menu or Settings: change mirroring, and say so if macOS didn't.
    func toggleMirrorFromUI() {
        guard let problem = requestMirror(.toggle), problem != "Cancelled" else { return }
        let alert = NSAlert()
        alert.messageText = "Mirroring didn't change"
        alert.informativeText = problem
        alert.runModal()
    }
}

/// "Mirror Main Screen to Prompter" with a checkmark, and why it's unavailable, for menus.
struct MirrorMenuItems: View {
    let show: ShowController
    @ObservedObject var mirror: DisplayMirror

    var body: some View {
        Button { show.toggleMirrorFromUI() } label: {
            if mirror.isMirrored {
                Label("Mirror Main Screen to Prompter", systemImage: "checkmark")
            } else {
                Text("Mirror Main Screen to Prompter")
            }
        }
        .disabled(!mirror.status.canToggle)
        if let reason = mirror.status.disabledReason {
            Text(reason)
        }
    }
}

/// The app menu item, with its shortcut (⌃⌘M; ⌥⌘M is Minimize All).
struct MirrorCommand: View {
    let show: ShowController
    @ObservedObject var mirror: DisplayMirror

    var body: some View {
        Button(mirror.isMirrored ? "Stop Mirroring to Prompter" : "Mirror Main Screen to Prompter") { show.toggleMirrorFromUI() }
            .keyboardShortcut("m", modifiers: [.command, .control])
            .disabled(!mirror.status.canToggle)
    }
}

/// Settings → Prompter, under Advanced.
struct MirrorSettingsRow: View {
    let show: ShowController
    @ObservedObject var mirror: DisplayMirror

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Mirror main screen to prompter", isOn: Binding(get: { mirror.isMirrored },
                                                                  set: { if $0 != mirror.isMirrored { show.toggleMirrorFromUI() } }))
                .disabled(!mirror.status.canToggle)
                .help(DisplayMirror.helpText)
            Text(mirror.status.disabledReason ?? "Shows the main screen (a Zoom call) in the glass; the prompter comes back when it stops.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
