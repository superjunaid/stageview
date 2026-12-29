import Foundation

/// The ways to take the backdrop off, one meaning each (0.17):
/// - **Blackout** is the live switch: the screen goes black and what's live stays ready (B, the
///   deck, the remote). It comes back exactly as it was.
/// - **Clear** takes the background off: nothing is live any more (⌘⌫, right-click, the remote).
/// - **Off** frees the screen: Screen = None in Settings → Screens, or Turn Backdrop Off (⇧⌘O),
///   which remembers the screen for Turn Backdrop On. This is the only way the backdrop window
///   goes away; the separate "Show the backdrop window" switch is gone.
enum BackdropControl {
    enum Action: Equatable {
        case blackout(SwitchRequest)
        case clear
        /// Screen = None, or back to the last screen.
        case power(SwitchRequest)
    }

    /// What the backdrop is doing, for the monitor, the chip and the menus.
    enum Status: Equatable {
        case off
        case waiting(String)
        case blackout
        case live(String)
        case empty
    }

    /// The last screen the backdrop was on, for Turn Backdrop On.
    static let lastScreenKey = "backdropLastScreen"

    /// The remote's and Stream Deck's action names, unchanged: blackout toggles, clear clears.
    /// (There never was a remote action for hiding the backdrop window.)
    static func remoteAction(_ name: String) -> Action? {
        switch name {
        case "blackout": return .blackout(.toggle)
        case "clear": return .clear
        default: return nil
        }
    }

    static func status(off: Bool, waitingFor: String?, blackout: Bool, live: String?) -> Status {
        if off { return .off }
        if let waitingFor { return .waiting(waitingFor) }
        if blackout { return .blackout }
        if let live { return .live(live) }
        return .empty
    }

    /// The screen name to switch to for a power request, or nil to leave it as it is.
    /// Turning on goes back to the last screen; with none remembered there's nothing to do.
    static func screenName(for request: SwitchRequest, current: String?, last: String?) -> String? {
        let isOff = current == nil || current == ShowController.backdropOffName
        let wantOn = request.apply(to: !isOff)
        if wantOn == !isOff { return nil }
        if wantOn {
            guard let last, !last.isEmpty else { return nil }
            return last
        }
        return ShowController.backdropOffName
    }

    /// The Show menu's title for the power switch.
    static func powerTitle(off: Bool) -> String { off ? "Turn Backdrop On" : "Turn Backdrop Off" }
}

extension ShowController {
    /// Every backdrop switch goes through here: the deck, keys, menus and the remote.
    func perform(_ action: BackdropControl.Action) {
        switch action {
        case .blackout(let request):
            let next = request.apply(to: blackout)
            if next != blackout { blackout = next }
        case .clear:
            clear()
        case .power(let request):
            // A screen picked before 0.17 wasn't remembered yet.
            if let current = backdropScreenName, !current.isEmpty {
                UserDefaults.standard.set(current, forKey: BackdropControl.lastScreenKey)
            }
            let last = UserDefaults.standard.string(forKey: BackdropControl.lastScreenKey)
            if let name = BackdropControl.screenName(for: request, current: backdropScreenName, last: last) {
                backdropScreenName = name
            }
        }
    }

    var backdropStatus: BackdropControl.Status {
        BackdropControl.status(off: backdropOff, waitingFor: backdropWaiting ? backdropScreenName : nil,
                               blackout: blackout, live: live.map(displayName))
    }

    /// Turn Backdrop On needs a screen to go back to.
    var canTurnBackdropOn: Bool {
        !(UserDefaults.standard.string(forKey: BackdropControl.lastScreenKey) ?? "").isEmpty
    }
}

/// The speeds a backdrop video can play at: slower is calmer behind someone talking.
enum BackdropSpeed {
    static let key = "backdropVideoSpeed"
    static let choices: [Double] = [0.25, 0.5, 0.75, 1]

    static func label(_ speed: Double) -> String {
        speed == 1 ? "Normal" : "\(Int((speed * 100).rounded()))%"
    }

    /// The remembered speed, or normal when there's none or it isn't one of the choices.
    static func stored(_ defaults: UserDefaults) -> Double {
        guard let speed = defaults.object(forKey: key) as? Double, choices.contains(speed) else { return 1 }
        return speed
    }
}
