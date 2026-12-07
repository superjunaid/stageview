import CoreImage
import Foundation

// Web overlays: browser-source pages (VOCA's live captions and graphics, Streamlabs alerts,
// your own HTML) drawn over the camera picture, the backdrop, or both. Each page runs in its
// own transparent web view (WebOverlayRenderer.swift); this file is the part without WebKit:
// the saved list, URL checks, remote commands and the latest frames the capture queue reads.
//
// Order in the program: camera (with the look and green-screen background), then overlays set
// to "Below lower third", then the lower third, then overlays set to "Above lower third" (the
// default, so captions sit on top). Clean and ISO files never get them.

// MARK: - Model

/// Where an overlay shows. Camera is the program (the preview and the program recording; never
/// the clean copy or ISO), the same word the lower third uses.
enum WebOverlayTarget: String, Codable, CaseIterable, Identifiable {
    case program, backdrop, both

    var id: String { rawValue }

    var label: String {
        switch self {
        case .program: return "Camera"
        case .backdrop: return "Backdrop"
        case .both: return "Both"
        }
    }

    var onProgram: Bool { self != .backdrop }
    var onBackdrop: Bool { self != .program }

    /// From a saved or remote value; "camera" means the program too.
    init?(name: String) {
        switch name.lowercased() {
        case "program", "camera": self = .program
        case "backdrop": self = .backdrop
        case "both": self = .both
        default: return nil
        }
    }
}

/// Where an overlay sits relative to the lower third on the camera picture.
enum WebOverlayOrder: String, Codable, CaseIterable, Identifiable {
    case aboveLowerThird, belowLowerThird

    var id: String { rawValue }

    var label: String {
        switch self {
        case .aboveLowerThird: return "Above lower third"
        case .belowLowerThird: return "Below lower third"
        }
    }
}

/// One browser-source overlay.
struct WebOverlay: Codable, Equatable, Identifiable {
    static let currentVersion = 1
    /// Most people use one (VOCA); a few pages at once is plenty for a live show.
    static let maxCount = 4
    static let frameRates = [15, 24, 30]
    static let defaultFrameRate = 30
    /// What OBS puts on a browser source by default: a transparent page with no margins or scroll bars.
    static let defaultCSS = "body { background-color: rgba(0, 0, 0, 0); margin: 0px auto; overflow: hidden; }"

    var id = UUID()
    var name: String
    var url: String
    var enabled = true
    var target = WebOverlayTarget.program
    /// 0-100.
    var opacity = 100
    /// Added to the page as a style sheet once it has loaded.
    var css = WebOverlay.defaultCSS
    var order = WebOverlayOrder.aboveLowerThird
    /// How often the camera picture takes a new frame of the page.
    var frameRate = WebOverlay.defaultFrameRate

    init(id: UUID = UUID(), name: String, url: String, enabled: Bool = true, target: WebOverlayTarget = .program,
         opacity: Int = 100, css: String = WebOverlay.defaultCSS, order: WebOverlayOrder = .aboveLowerThird,
         frameRate: Int = WebOverlay.defaultFrameRate) {
        self.id = id
        self.name = name
        self.url = url
        self.enabled = enabled
        self.target = target
        self.opacity = Self.clampOpacity(opacity)
        self.css = css
        self.order = order
        self.frameRate = Self.clampFrameRate(frameRate)
    }

    // Missing or unknown values (an older or newer save, a hand edit) fall back to the defaults
    // rather than losing the overlay.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? "Overlay"
        url = ((try? c.decodeIfPresent(String.self, forKey: .url)) ?? nil) ?? ""
        enabled = ((try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil) ?? true
        target = ((try? c.decodeIfPresent(String.self, forKey: .target)) ?? nil).flatMap(WebOverlayTarget.init(name:)) ?? .program
        opacity = Self.clampOpacity(((try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? nil).map { Int($0.rounded()) } ?? 100)
        css = ((try? c.decodeIfPresent(String.self, forKey: .css)) ?? nil) ?? Self.defaultCSS
        order = ((try? c.decodeIfPresent(String.self, forKey: .order)) ?? nil).flatMap(WebOverlayOrder.init(rawValue:)) ?? .aboveLowerThird
        frameRate = Self.clampFrameRate(((try? c.decodeIfPresent(Int.self, forKey: .frameRate)) ?? nil) ?? Self.defaultFrameRate)
    }

    static func clampOpacity(_ value: Int) -> Int { min(max(value, 0), 100) }

    /// The nearest offered frame rate.
    static func clampFrameRate(_ value: Int) -> Int {
        frameRates.min { abs($0 - value) < abs($1 - value) } ?? defaultFrameRate
    }

    /// The page's address, when it's one StageView will open.
    var validURL: URL? { try? WebOverlayURL.validate(url).get() }
}

/// The saved list and the all-overlays switch.
struct WebOverlayStore {
    static let key = "webOverlays"
    static let onKey = "webOverlaysOn"

    private struct Saved: Codable {
        var version = WebOverlay.currentVersion
        var overlays: [WebOverlay]

        init(overlays: [WebOverlay]) {
            self.overlays = overlays
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? WebOverlay.currentVersion
            overlays = try c.decode([WebOverlay].self, forKey: .overlays)
        }
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The saved overlays: at most four, names made unique (Stream Deck links pick by name).
    func load() -> [WebOverlay] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        let decoder = JSONDecoder()
        let overlays = (try? decoder.decode(Saved.self, from: data).overlays)
            ?? (try? decoder.decode([WebOverlay].self, from: data))  // a bare list
            ?? []
        return Self.normalized(overlays)
    }

    func save(_ overlays: [WebOverlay]) {
        guard let data = try? JSONEncoder().encode(Saved(overlays: Self.normalized(overlays))) else { return }
        defaults.set(data, forKey: Self.key)
    }

    /// The all-overlays switch (the Record bar's Overlays button), on unless switched off.
    var allOn: Bool {
        get { defaults.object(forKey: Self.onKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.onKey) }
    }

    static func normalized(_ overlays: [WebOverlay]) -> [WebOverlay] {
        var seen: Set<UUID> = []
        var names: Set<String> = []
        var out: [WebOverlay] = []
        for var overlay in overlays where out.count < WebOverlay.maxCount {
            if seen.contains(overlay.id) { overlay.id = UUID() }
            seen.insert(overlay.id)
            overlay.name = uniqueName(overlay.name, taken: names)
            names.insert(WebOverlayCommand.key(overlay.name))
            out.append(overlay)
        }
        return out
    }

    /// "VOCA", or "VOCA 2" when that's taken (names compare like the remote does).
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Overlay" : name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard taken.contains(WebOverlayCommand.key(base)) else { return base }
        var number = 2
        while taken.contains(WebOverlayCommand.key("\(base) \(number)")) { number += 1 }
        return "\(base) \(number)"
    }
}

// MARK: - Addresses

/// Which pages an overlay may open: http and https pages (local ones included, which is where
/// VOCA serves its overlay) and HTML files on this Mac. Nothing else (no javascript:, data:,
/// about: or other schemes).
enum WebOverlayURL {
    enum Problem: Error, Equatable {
        case empty
        case unsupportedScheme(String)
        case missingHost
        case fileNotFound

        var message: String {
            switch self {
            case .empty: return "Paste the overlay's address (its browser-source URL)."
            case .unsupportedScheme(let scheme): return "StageView opens http, https and file addresses, not \(scheme):."
            case .missingHost: return "That address has no server name."
            case .fileNotFound: return "There's no file at that address."
            }
        }
    }

    static let allowedSchemes: Set<String> = ["http", "https", "file"]

    static func validate(_ text: String) -> Result<URL, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        // "localhost:8080/overlay" and "127.0.0.1:9000" as pasted: http.
        let withScheme = hasScheme(trimmed) ? trimmed : "http://" + trimmed
        guard let url = URL(string: withScheme), let scheme = url.scheme?.lowercased() else { return .failure(.missingHost) }
        guard allowedSchemes.contains(scheme) else { return .failure(.unsupportedScheme(scheme)) }
        if scheme == "file" {
            guard FileManager.default.fileExists(atPath: url.path) else { return .failure(.fileNotFound) }
            return .success(url)
        }
        guard let host = url.host, !host.isEmpty else { return .failure(.missingHost) }
        return .success(url)
    }

    /// Whether `text` starts with a scheme ("https://", "file:", "javascript:"), as opposed to a
    /// host and port ("localhost:8080").
    private static func hasScheme(_ text: String) -> Bool {
        if text.contains("://") { return true }
        guard let colon = text.firstIndex(of: ":") else { return false }
        let scheme = text[..<colon]
        let rest = text[text.index(after: colon)...]
        // A port number after the colon means host:port.
        if let first = rest.first, first.isNumber { return false }
        return !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || "+-.".contains($0) }
    }

    /// This Mac or the local network (VOCA, a tool on another Mac in the studio).
    static func isLocal(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        guard let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" || host == "[::1]" || !host.contains(".") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, let second): return (16...31).contains(second)
        default: return false
        }
    }
}

// MARK: - Status

enum WebOverlayStatus: Equatable {
    case off
    case loading
    case live
    case failed(String)

    var text: String {
        switch self {
        case .off: return "Off"
        case .loading: return "Loading"
        case .live: return "Live"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }
}

/// How long to wait before trying a failed page again: 1, 2, 4, 8, 16, 30 seconds, then every
/// 30 seconds (VOCA might not be open yet; it's picked up when it is).
enum WebOverlayRetry {
    static func delay(attempt: Int) -> TimeInterval {
        min(30, pow(2, Double(max(attempt, 0))))
    }
}

// MARK: - Remote commands

/// `overlay&name=<name>&state=on|off|toggle` and `overlays&state=on|off|toggle` from the phone,
/// Stream Deck keys, or anything that can call a URL (VOCA on a trigger word). `overlay`
/// without a name is still the lower third, as it always was.
enum WebOverlayCommand: Equatable {
    case one(name: String, SwitchRequest)
    case all(SwitchRequest)

    static func parse(action: String, name: String?, state: String?) -> WebOverlayCommand? {
        let request = state.flatMap { SwitchRequest(rawValue: $0.lowercased()) } ?? .toggle
        switch action {
        case "overlays": return .all(request)
        case "overlay":
            guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return .one(name: name, request)
        default: return nil
        }
    }

    /// Names compare without case, spaces or punctuation: "voca-captions" finds "VOCA Captions".
    static func key(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Applies the command to the list and the all-overlays switch; the reason when it can't.
    /// Turning one overlay on also turns the all-overlays switch on, so it really shows.
    static func apply(_ command: WebOverlayCommand, to overlays: inout [WebOverlay], allOn: inout Bool) -> String? {
        switch command {
        case .all(let request):
            allOn = request.apply(to: allOn)
            return nil
        case .one(let name, let request):
            guard let index = overlays.firstIndex(where: { key($0.name) == key(name) }) else {
                return "There's no web overlay called \(name)."
            }
            let showing = allOn && overlays[index].enabled
            let show = request.apply(to: showing)
            if show {
                overlays[index].enabled = true
                allOn = true
            } else {
                overlays[index].enabled = false
            }
            return nil
        }
    }
}

// MARK: - Frames for the capture queue

/// One overlay's latest frame, as the compositor uses it.
struct WebOverlayFrame {
    let image: CIImage
    /// 0-1.
    let opacity: CGFloat
    let order: WebOverlayOrder
}

/// The latest frame of each camera overlay, behind a lock. Web views hand in frames whenever a
/// snapshot is ready; the capture queue takes whatever is newest, so it never waits for a page.
final class WebOverlayLayers: @unchecked Sendable {
    private struct Entry {
        var image: CIImage?
        var opacity: CGFloat
        var order: WebOverlayOrder
        var position: Int
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var visible = true
    private var frameSize = CGSize(width: 1920, height: 1080)

    /// Which overlays are on the camera, in list order, with their opacity and order. Others go.
    func configure(_ overlays: [WebOverlay]) {
        lock.withLock {
            var next: [UUID: Entry] = [:]
            for (position, overlay) in overlays.enumerated() where overlay.enabled && overlay.target.onProgram {
                next[overlay.id] = Entry(image: entries[overlay.id]?.image, opacity: CGFloat(overlay.opacity) / 100,
                                         order: overlay.order, position: position)
            }
            entries = next
        }
    }

    /// A new frame of an overlay's page; ignored for overlays that aren't on the camera.
    func setImage(_ image: CIImage?, for id: UUID) {
        lock.withLock { entries[id]?.image = image }
    }

    /// The all-overlays switch.
    func setVisible(_ visible: Bool) {
        lock.withLock { self.visible = visible }
    }

    /// The frames to put on this camera frame, in list order.
    func current() -> [WebOverlayFrame] {
        lock.withLock {
            guard visible else { return [] }
            return entries.values.sorted { $0.position < $1.position }.compactMap { entry in
                guard let image = entry.image, entry.opacity > 0 else { return nil }
                return WebOverlayFrame(image: image, opacity: entry.opacity, order: entry.order)
            }
        }
    }

    var hasFrames: Bool { !current().isEmpty }

    /// The camera picture's size, written by the compositor, so pages are drawn at its size.
    var programSize: CGSize {
        get { lock.withLock { frameSize } }
        set { lock.withLock { frameSize = newValue } }
    }
}
