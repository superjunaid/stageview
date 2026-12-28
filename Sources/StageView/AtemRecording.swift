import Foundation

/// Recording on the ATEM along with StageView, under the same file name. Takes what the switcher
/// reports and the time, and gives back commands; never holds up StageView's own recording.
///
/// It only stops a recording it started, and puts the ATEM's own file name back afterwards.
struct AtemRecording: Equatable {
    enum Phase: Equatable { case idle, naming, starting, running, stopping }

    private(set) var phase = Phase.idle
    /// Why the ATEM isn't recording too, or didn't do as asked. Cleared by the next recording.
    private(set) var note: String?
    private var name = ""
    private var ownName: String?
    private var since: TimeInterval = 0

    static let nameWait: TimeInterval = 1.5
    static let startWait: TimeInterval = 5
    static let stopWait: TimeInterval = 15

    mutating func begin(name wanted: String, state: AtemState, connected: Bool, now: TimeInterval) -> [AtemBlock] {
        note = nil
        guard connected else { return refuse("The ATEM isn't connected, so only StageView is recording.") }
        guard phase == .idle else { return refuse("The ATEM was still saving its last recording, so only StageView is recording.") }
        guard !state.recording else {
            return refuse("The ATEM was already recording, so it kept its own file name. Stop it on the ATEM.")
        }
        if let problem = state.recordProblem { return refuse("Only StageView is recording: \(problem).") }
        name = Self.safe(wanted)
        ownName = state.recordingName
        since = now
        phase = .naming
        return [.recordingName(name)]
    }

    /// StageView stopped recording, or its countdown was cancelled.
    mutating func end(connected: Bool, now: TimeInterval) -> [AtemBlock] {
        switch phase {
        case .idle, .stopping: return []
        case .naming:
            phase = .idle
            return connected ? restore() : []
        case .starting, .running:
            since = now
            guard connected else {
                phase = .idle
                note = "The ATEM isn't connected, so it may still be recording. Stop it on the ATEM."
                return []
            }
            phase = .stopping
            return [.record(false)]
        }
    }

    /// Call with every status, and often.
    mutating func follow(_ state: AtemState, connected: Bool, now: TimeInterval) -> [AtemBlock] {
        let waited = now - since
        switch phase {
        case .idle: return []
        case .naming:
            guard connected else {
                phase = .idle
                note = "The ATEM isn't connected, so only StageView is recording."
                return []
            }
            let named = state.recordingName == name
            guard named || waited > Self.nameWait else { return [] }
            if !named { note = "The ATEM didn't take the file name. Its files are named \(state.recordingName ?? "by the ATEM")." }
            phase = .starting
            since = now
            return [.record(true)]
        case .starting:
            if connected, state.recording { phase = .running; return [] }
            guard waited > Self.startWait else { return [] }
            phase = .idle
            note = "The ATEM didn't start recording. Only StageView is recording."
            // In case it starts late, with nobody to stop it.
            return connected ? [.record(false)] + restore() : []
        case .running:
            guard connected, !state.recording else { return [] }
            phase = .idle
            note = "The ATEM stopped recording before StageView did."
            return restore()
        case .stopping:
            // A moment for a recording that had only just been asked for to show up.
            if connected, !state.recording, waited > 1 { phase = .idle; return restore() }
            guard waited > Self.stopWait else { return [] }
            phase = .idle
            note = "The ATEM may still be recording. Stop it on the ATEM."
            return []
        }
    }

    private mutating func refuse(_ reason: String) -> [AtemBlock] {
        note = reason
        return []
    }

    private mutating func restore() -> [AtemBlock] {
        defer { ownName = nil }
        guard let ownName, ownName != name else { return [] }
        return [.recordingName(ownName)]
    }

    // MARK: Names

    /// The one name both files get: "Lighting basics 2026-12-28 at 10-05-00". No dots, because the
    /// ATEM drops what follows one as a file extension, and short enough for its 127 bytes.
    static func fileName(_ title: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH-mm-ss"
        return "\(safe(title, limit: 90)) \(formatter.string(from: date))"
    }

    static func safe(_ name: String, limit: Int = 127) -> String {
        let clean = name.replacingOccurrences(of: ". ", with: " ")
            .components(separatedBy: CharacterSet(charactersIn: ".\\/:*?\"<>|").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        var short = clean
        while short.utf8.count > limit { short.removeLast() }  // whole characters only
        short = short.trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? "StageView" : short
    }
}

extension AtemBlock {
    /// Sets only the file name: the first byte says which fields count.
    static func recordingName(_ name: String) -> AtemBlock {
        var data = Data([1])
        data.append(contentsOf: name.utf8.prefix(127))
        data.append(Data(count: 144 - data.count))
        return AtemBlock(name: "CRMS", payload: data)
    }

    static func record(_ on: Bool) -> AtemBlock { AtemBlock(name: "RcTM", payload: Data([on ? 1 : 0, 0, 0, 0])) }
}
