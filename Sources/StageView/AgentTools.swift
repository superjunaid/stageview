import Foundation
import StageViewAgent

/// What an AI agent sees in get_status (and after every action): the studio in one object.
struct StudioStatus: Codable, Equatable {
    struct Backdrop: Codable, Equatable {
        /// live, blackout, empty, off (Screen = None) or waiting (its screen isn't connected).
        var state: String
        var live: String?
        var liveID: String?
        var kind: String?
        var blackout: Bool
    }
    struct Recording: Codable, Equatable {
        var recording: Bool
        var paused: Bool
        /// Seconds left before a recording starts.
        var countdown: Int?
        /// Recorded time so far (paused time not counted).
        var elapsedSeconds: Int?
        var elapsed: String?
        /// The last take's file name.
        var lastTake: String?
        var lastTakeStarred: Bool
        var canContinueLastTake: Bool
    }
    struct Prompter: Codable, Equatable {
        var script: String?
        var scriptID: String?
        /// folder or podglue.
        var source: String?
        var running: Bool
        /// The next word to read, and the script's length in words.
        var position: Int
        var words: Int
        var percent: Int
        var shown: Bool
        var clickThrough: Bool
        /// voice or timed.
        var following: String
    }
    struct Slides: Codable, Equatable {
        var deck: String
        var slide: Int
        var count: Int
    }
    struct Look: Codable, Equatable {
        var on: Bool
        /// off, natural, broadcast, warm_studio, vibrant or custom.
        var look: String
    }
    struct LowerThird: Codable, Equatable {
        var visible: Bool
        var title: String
        var subtitle: String
    }
    struct WebOverlay: Codable, Equatable {
        var name: String
        var enabled: Bool
        var showing: Bool
        var status: String
    }
    struct WebOverlays: Codable, Equatable {
        var on: Bool
        var items: [WebOverlay]
    }
    struct Signal: Codable, Equatable {
        /// good, warning or bad.
        var level: String
        /// green, amber or red: the dot on the camera preview.
        var dot: String
        var summary: String
        var detail: String?
        var camera: String?
    }
    struct PodGlue: Codable, Equatable {
        struct Episode: Codable, Equatable {
            var id: String
            var title: String
            var stage: String
        }
        var available: Bool
        var signedIn: Bool
        var episode: Episode?
        /// The last take was recorded for a PodGlue episode and can be sent to it.
        var lastTakeSendable: Bool
        /// sending 40%, sent, failed: reason.
        var send: String?
    }

    var mode: String
    var backdrop: Backdrop
    var recording: Recording
    var prompter: Prompter
    var slides: Slides?
    var look: Look
    var lowerThird: LowerThird
    var webOverlays: WebOverlays
    var signal: Signal
    var podglue: PodGlue

    /// A few lines a person could read out.
    var summary: String {
        var lines: [String] = ["Mode: \(mode)."]
        switch backdrop.state {
        case "live": lines.append("Backdrop: \(backdrop.live ?? "a background") is live.")
        case "blackout": lines.append("Backdrop: blacked out" + (backdrop.live.map { " (\($0) ready)." } ?? "."))
        case "off": lines.append("Backdrop: off (no screen chosen).")
        case "waiting": lines.append("Backdrop: waiting for its screen.")
        default: lines.append("Backdrop: nothing live.")
        }
        if let countdown = recording.countdown {
            lines.append("Recording: starting in \(countdown).")
        } else if recording.recording {
            lines.append("Recording: \(recording.paused ? "paused" : "recording"), \(recording.elapsed ?? "0:00:00").")
        } else {
            lines.append("Recording: not recording" + (recording.lastTake.map { "; last take \($0)\(recording.lastTakeStarred ? " (starred)" : "")." } ?? "."))
        }
        if let script = prompter.script {
            lines.append("Prompter: \(script), \(prompter.running ? "running" : "paused") at word \(prompter.position) of \(prompter.words) (\(prompter.percent)%)\(prompter.shown ? "" : ", hidden").")
        } else {
            lines.append("Prompter: no script open.")
        }
        if let slides { lines.append("Slides: \(slides.deck), slide \(slides.slide) of \(slides.count).") }
        lines.append("Look: \(look.on ? look.look : "off").")
        lines.append("Lower third: " + (lowerThird.visible ? "showing \(lowerThird.title)\(lowerThird.subtitle.isEmpty ? "" : ", \(lowerThird.subtitle)")." : "hidden."))
        if !webOverlays.items.isEmpty {
            let showing = webOverlays.items.filter(\.showing).map(\.name)
            lines.append("Web overlays: \(webOverlays.on ? "on" : "off")" + (showing.isEmpty ? "." : " (showing \(showing.joined(separator: ", ")))."))
        }
        lines.append("Camera signal: \(signal.dot), \(signal.summary)" + (signal.detail.map { ". \($0)" } ?? "."))
        if podglue.available {
            if !podglue.signedIn {
                lines.append("PodGlue: signed out.")
            } else if let episode = podglue.episode {
                lines.append("PodGlue: \(episode.title) (\(PodGlueStage.label(for: episode.stage))) open" + (podglue.send.map { "; last take \($0)." } ?? "."))
            } else {
                lines.append("PodGlue: signed in, no episode open.")
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct ScriptListing: Codable, Equatable {
    var id: String
    var title: String
    var folder: String
    var words: Int
    var minutes: Int
    var takes: Int
    var open: Bool
}

struct BackgroundListing: Codable, Equatable {
    var id: String
    var name: String
    var file: String
    var kind: String
    var live: Bool
}

/// Something the studio wouldn't do, in words for the agent.
struct StudioRefusal: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Everything AI agents can do in StageView. LiveStudio does it with the real controllers;
/// tests use a double. Each action throws StudioRefusal when there's nothing to do, and may
/// return a note on what happened.
@MainActor
protocol StudioControl: AnyObject {
    func status() -> StudioStatus
    func setMode(_ mode: ShowController.Mode)

    func startRecording() throws -> String?
    func stopRecording() throws -> String?
    func setRecordingPaused(_ paused: Bool) throws
    func continueLastTake() throws
    func starBestTake() throws

    /// The script folder's scripts; refuses when no folder is chosen.
    func scripts() throws -> [ScriptListing]
    func loadScript(id: String) throws
    func rehearse(_ running: Bool) throws
    func restartScript() throws
    func setPrompterShown(_ shown: Bool) throws -> String?
    func setClickThrough(_ on: Bool) throws

    func backgrounds() -> [BackgroundListing]
    func goLive(id: String) throws
    func stepBackground(_ delta: Int) throws
    func setBlackout(_ on: Bool)
    func clearBackdrop()
    func stepSlide(_ delta: Int) throws

    func setLook(_ preset: LookPreset?) throws
    func setLowerThird(title: String?, subtitle: String?, visible: Bool)
    func overlays(_ command: WebOverlayCommand) throws

    /// Refuses when PodGlue isn't in this build or StageView isn't signed in.
    func requirePodGlue() throws
    var chosenShowID: String? { get }
    func shows() async throws -> [PodGlueShow]
    func episodes(show: String, stage: String?, query: String?) async throws -> [PodGlueEpisodeSummary]
    func episode(id: String) async throws -> PodGlueEpisode
    /// Opens the episode's script in the prompter; a note when it has no script yet.
    func openEpisode(_ summary: PodGlueEpisodeSummary) async throws -> String?
    /// Starts sending the last take; returns the episode's title.
    func sendLastTake() throws -> String
}

/// Carries out one tool call: checks and matches the arguments, calls the studio, and words the
/// result. The tool names and arguments are AgentCatalog's.
@MainActor
final class AgentToolRunner {
    let studio: StudioControl

    init(studio: StudioControl) {
        self.studio = studio
    }

    func run(_ call: AgentCall) async -> AgentReply {
        guard let tool = AgentCatalog.tool(named: call.tool) else {
            return .failure("StageView doesn't have a tool called \(call.tool).")
        }
        if let problem = AgentCatalog.problem(with: call.arguments, for: tool) {
            return .failure("Invalid arguments: \(problem).")
        }
        do {
            return try await perform(call.tool, call.arguments)
        } catch let refusal as StudioRefusal {
            return .failure(refusal.message, data: statusData())
        } catch let refusal as AmbiguousMatch {
            return .failure(refusal.message, data: ["candidates": .array(refusal.candidates.map { ["id": .string($0.id), "name": .string($0.name)] })])
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func statusData() -> JSONValue { .from(studio.status()) }

    /// Done: the words, then the status as it is now.
    private func done(_ text: String) -> AgentReply {
        let status = studio.status()
        return AgentReply(ok: true, text: text, data: .from(status))
    }

    private func perform(_ name: String, _ args: JSONValue) async throws -> AgentReply {
        switch name {
        case "get_status":
            let status = studio.status()
            return AgentReply(ok: true, text: status.summary, data: .from(status))
        case "set_mode":
            let mode = ShowController.Mode(rawValue: args["mode"]?.stringValue ?? "")!
            studio.setMode(mode)
            return done("Switched to \(mode.title) mode.")

        // Recording
        case "start_recording":
            let note = try studio.startRecording()
            return done(note ?? "Recording.")
        case "stop_recording":
            let note = try studio.stopRecording()
            return done(note ?? "Recording stopped; the take is saved.")
        case "pause_recording":
            try studio.setRecordingPaused(true)
            return done("Recording paused.")
        case "resume_recording":
            try studio.setRecordingPaused(false)
            return done("Recording resumed.")
        case "continue_last_take":
            try studio.continueLastTake()
            return done("Continuing the last take: a new part is recording and joins onto it when stopped.")
        case "star_best_take":
            try studio.starBestTake()
            return done("Starred the last take as the best take.")

        // Prompter
        case "list_scripts":
            let scripts = try studio.scripts()
            let text = scripts.isEmpty ? "The script folder has no scripts." : scripts.map {
                "\($0.open ? "▶ " : "")\($0.title)\($0.folder.isEmpty ? "" : " (\($0.folder))"), \($0.words) words, about \($0.minutes) min, \($0.takes) take\($0.takes == 1 ? "" : "s") [id: \($0.id)]"
            }.joined(separator: "\n")
            return AgentReply(ok: true, text: text, data: ["scripts": .from(scripts)])
        case "load_script":
            let scripts = try studio.scripts()
            let wanted = args["script"]?.stringValue ?? ""
            let match = try Self.pick(wanted, kind: "script", from: scripts.map {
                FuzzyMatch.Candidate(id: $0.id, name: $0.title,
                                     aliases: [URL(fileURLWithPath: $0.id).deletingPathExtension().lastPathComponent])
            })
            try studio.loadScript(id: match.id)
            return done("Loaded \(match.name) in the prompter.")
        case "rehearse":
            let start = args["action"]?.stringValue == "start"
            try studio.rehearse(start)
            return done(start ? "The prompter is rolling (rehearsal, not recording)." : "The prompter is paused.")
        case "restart_script":
            try studio.restartScript()
            return done("The prompter is back at the top of the script.")
        case "show_prompter":
            let note = try studio.setPrompterShown(true)
            return done(note ?? "The prompter is showing.")
        case "hide_prompter":
            let note = try studio.setPrompterShown(false)
            return done(note ?? "The prompter is hidden.")
        case "set_prompter_click_through":
            let on = args["on"]?.boolValue ?? false
            try studio.setClickThrough(on)
            return done(on ? "Click-through is on: clicks go to the window behind the prompter." : "Click-through is off.")

        // Backdrop
        case "list_backgrounds":
            let items = studio.backgrounds()
            let text = items.isEmpty ? "The library has no backgrounds." : items.map {
                "\($0.live ? "● " : "")\($0.name) (\($0.kind)) [id: \($0.id)]"
            }.joined(separator: "\n")
            return AgentReply(ok: true, text: text, data: ["backgrounds": .from(items)])
        case "go_live":
            let items = studio.backgrounds()
            guard !items.isEmpty else { throw StudioRefusal("The library has no backgrounds. Add some in Backdrop mode first.") }
            let match = try Self.pick(args["background"]?.stringValue ?? "", kind: "background", from: items.map {
                FuzzyMatch.Candidate(id: $0.id, name: $0.name, aliases: [$0.file])
            })
            try studio.goLive(id: match.id)
            return done("\(match.name) is live on the backdrop.")
        case "next_background":
            try studio.stepBackground(1)
            return done("Next background is live.")
        case "previous_background":
            try studio.stepBackground(-1)
            return done("Previous background is live.")
        case "blackout":
            let on = args["on"]?.boolValue ?? false
            studio.setBlackout(on)
            return done(on ? "The backdrop is blacked out." : "The backdrop is back.")
        case "clear_backdrop":
            studio.clearBackdrop()
            return done("Cleared the backdrop: nothing is live.")

        // Slides
        case "next_slide":
            try studio.stepSlide(1)
            return done("Next slide.")
        case "previous_slide":
            try studio.stepSlide(-1)
            return done("Previous slide.")

        // Look
        case "set_look":
            let name = args["look"]?.stringValue ?? "off"
            let preset = name == "off" ? nil : LookPreset.named(name)
            try studio.setLook(preset)
            return done(preset.map { "The look is \($0.label)." } ?? "The look is off.")

        // Lower third
        case "show_lower_third":
            studio.setLowerThird(title: args["title"]?.stringValue, subtitle: args["subtitle"]?.stringValue, visible: true)
            return done("The lower third is showing.")
        case "hide_lower_third":
            studio.setLowerThird(title: nil, subtitle: nil, visible: false)
            return done("The lower third is hidden.")

        // Web overlays
        case "set_overlay":
            let overlay = args["name"]?.stringValue ?? ""
            let on = args["on"]?.boolValue ?? false
            try studio.overlays(.one(name: overlay, on ? .on : .off))
            return done("\(overlay) is \(on ? "on" : "off").")
        case "set_all_overlays":
            let on = args["on"]?.boolValue ?? false
            try studio.overlays(.all(on ? .on : .off))
            return done(on ? "Web overlays are on." : "Web overlays are off.")

        // PodGlue
        case "list_episodes":
            try studio.requirePodGlue()
            let show = try await pickShow(args["show"]?.stringValue)
            let episodes = try await studio.episodes(show: show.id, stage: args["stage"]?.stringValue,
                                                     query: args["query"]?.stringValue)
            let text = episodes.isEmpty ? "No episodes in \(show.name) match." : "\(show.name):\n" + episodes.map {
                "\($0.number.map { "\($0) " } ?? "")\($0.title) (\(PodGlueStage.label(for: $0.stage))) [id: \($0.id)]"
            }.joined(separator: "\n")
            return AgentReply(ok: true, text: text, data: [
                "show": ["id": .string(show.id), "name": .string(show.name)],
                "episodes": .array(episodes.map { episode in
                    var fields: [String: JSONValue] = ["id": .string(episode.id), "title": .string(episode.title),
                                                       "stage": .string(episode.stage)]
                    if let number = episode.number { fields["number"] = .string(number) }
                    return .object(fields)
                }),
            ])
        case "load_episode_script":
            try studio.requirePodGlue()
            let wanted = args["episode"]?.stringValue ?? ""
            let show = try await pickShow(args["show"]?.stringValue)
            var listed = try await studio.episodes(show: show.id, stage: nil, query: wanted)
            if listed.isEmpty { listed = try await studio.episodes(show: show.id, stage: nil, query: nil) }
            let summary: PodGlueEpisodeSummary
            if let exact = listed.first(where: { $0.id == wanted }) {
                summary = exact
            } else {
                switch FuzzyMatch.find(wanted, in: listed.map { FuzzyMatch.Candidate(id: $0.id, name: $0.title) }) {
                case .found(let match):
                    summary = listed.first { $0.id == match.id }!
                case .ambiguous(let matches):
                    throw AmbiguousMatch(kind: "episode", query: wanted, candidates: matches)
                case .none(let suggestions):
                    // Perhaps an id from another list.
                    guard let episode = try? await studio.episode(id: wanted) else {
                        throw AmbiguousMatch(kind: "episode", query: wanted, candidates: suggestions, none: true)
                    }
                    summary = PodGlueEpisodeSummary(id: episode.id, title: episode.title, seasonNumber: nil,
                                                    episodeNumber: nil, stage: episode.stage, guestId: episode.guestId)
                }
            }
            let note = try await studio.openEpisode(summary)
            return done("Loaded \(summary.title) in the prompter." + (note.map { " \($0)" } ?? ""))
        case "send_take_to_podglue":
            guard args["confirm"]?.boolValue == true else {
                throw StudioRefusal("Not sent. Sending uploads the take off this Mac: ask the person, then call again with confirm: true.")
            }
            let title = try studio.sendLastTake()
            return done("Sending the last take to \(title) in PodGlue. get_status shows the progress.")
        default:
            throw StudioRefusal("StageView doesn't have a tool called \(name).")
        }
    }

    private func pickShow(_ wanted: String?) async throws -> (id: String, name: String) {
        let shows = try await studio.shows()
        guard !shows.isEmpty else { throw StudioRefusal("No PodGlue shows yet. Choose which shows StageView can use when you sign in.") }
        guard let wanted, !wanted.isEmpty else {
            let show = shows.first { $0.id == studio.chosenShowID } ?? shows[0]
            return (show.id, show.name)
        }
        let match = try Self.pick(wanted, kind: "show", from: shows.map { FuzzyMatch.Candidate(id: $0.id, name: $0.name) })
        return (match.id, match.name)
    }

    struct AmbiguousMatch: Error {
        let kind: String
        let query: String
        let candidates: [FuzzyMatch.Candidate]
        var none = false

        var message: String {
            let list = candidates.map { "\($0.name) [id: \($0.id)]" }.joined(separator: "; ")
            if none {
                return "No \(kind) matches \"\(query)\"." + (candidates.isEmpty ? "" : " Closest: \(list).")
            }
            return "\"\(query)\" matches \(candidates.count) \(kind)s: \(list). Ask which one, then call again with its id."
        }
    }

    static func pick(_ wanted: String, kind: String, from candidates: [FuzzyMatch.Candidate]) throws -> FuzzyMatch.Candidate {
        switch FuzzyMatch.find(wanted, in: candidates) {
        case .found(let match): return match
        case .ambiguous(let matches): throw AmbiguousMatch(kind: kind, query: wanted, candidates: matches)
        case .none(let suggestions): throw AmbiguousMatch(kind: kind, query: wanted, candidates: suggestions, none: true)
        }
    }
}
