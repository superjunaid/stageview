import Foundation

/// One tool an AI agent can call: what it does, in words an agent can act on, and its arguments.
public struct AgentTool: Sendable {
    public let name: String
    public let title: String
    public let description: String
    /// A JSON Schema object for the arguments.
    public let inputSchema: JSONValue
    /// Only reads (status, lists); changes nothing in the studio.
    public let readOnly: Bool
    /// Calling it twice with the same arguments does no more than calling it once.
    public let idempotent: Bool
    /// Talks to a service outside this Mac (PodGlue).
    public let openWorld: Bool

    /// The tools/list entry.
    public var listing: JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            // Nothing StageView offers deletes anything, so no tool is destructive.
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": false,
                "idempotentHint": .bool(idempotent),
                "openWorldHint": .bool(openWorld),
            ],
        ]
    }
}

/// Every tool StageView offers AI agents. The MCP helper lists these without StageView running;
/// StageView carries them out (AgentToolRunner).
public enum AgentCatalog {
    public static let looks = ["off", "natural", "broadcast", "warm_studio", "vibrant"]
    public static let modes = ["record", "present", "backdrop"]
    public static let stages = ["idea", "pre_production", "recorded", "editing", "ready", "published"]

    public static let tools: [AgentTool] = [
        tool("get_status", "Get studio status",
             "What StageView is doing right now: the mode, what's live on the backdrop and whether it's blacked out, "
                + "recording (paused, elapsed time), the script in the prompter and where the reader is, the slide, "
                + "the camera look, the lower third, web overlays, camera signal health and the PodGlue episode. "
                + "Call this first, and again after an action to check it worked.",
             readOnly: true),
        tool("set_mode", "Set mode",
             "Switch the control window to Record (scripts and prompter), Present (slides) or Backdrop (backgrounds).",
             properties: ["mode": enumeration("The mode to switch to.", modes)], required: ["mode"], idempotent: true),

        // Recording
        tool("start_recording", "Start recording",
             "Start recording the program (camera with graphics). With the countdown on (Settings → Recording) it "
                + "starts after 3 seconds. The prompter rolls with the recording. Check with the person before you "
                + "start a take they didn't ask for.",
             idempotent: true),
        tool("stop_recording", "Stop recording",
             "Stop the recording and save the take (or cancel a countdown that hasn't finished). The file is kept; "
                + "nothing is deleted.",
             idempotent: true),
        tool("pause_recording", "Pause recording",
             "Pause the recording in progress. The prompter holds its place. Resume continues the same file.",
             idempotent: true),
        tool("resume_recording", "Resume recording", "Resume a paused recording.", idempotent: true),
        tool("continue_last_take", "Continue last take",
             "Record a new part and join it onto the end of the last take, as one take, picking the prompter up "
                + "at the line where the take stopped. Only when nothing is recording."),
        tool("star_best_take", "Star best take",
             "Star the take just recorded as the script's best take (it gets a \"Best Take\" Finder tag and, with "
                + "Finish automatically on, a finished version).",
             idempotent: true),
        tool("get_take_cover", "Get take cover",
             "The cover still StageView picked for a starred take: its file, the moment in the recording, the "
                + "score, which recording it came from (ISO camera, clean copy or program) and why, or why there "
                + "isn't one. Leave take out for the most recent starred take.",
             properties: ["take": string("The script's title, or the take's file name (or part of either).")],
             readOnly: true, idempotent: true),
        tool("get_take_cleanup", "Get take clean-up",
             "The cuts Clean Up proposed for a take: lines read again, false starts, asides that aren't in the "
                + "script and long pauses, each with its time, the words it removes, why, and whether it's ticked; "
                + "and whether the person has looked them over or the take was finished with them. Only reads: "
                + "nothing is cut or finished. Clean Up runs when the person opens it on a take in StageView, or "
                + "when a take is starred with Finish automatically on. Leave take out for the most recent one.",
             properties: ["take": string("The script's title, or the take's file name (or part of either).")],
             readOnly: true, idempotent: true),
        tool("get_take_trailer_plan", "Get take trailer plan",
             "The trailer planned for a take: its bites in order (hook, points, payoff, close), each with its time in "
                + "the take, length and words, the total length against the 30 s or 45 s it aims for, the title (and "
                + "whether Apple's on-device model suggested it), the end card line, the music file and the files made. "
                + "Only reads: nothing is planned, changed or made. A trailer is planned when the person opens Trailer "
                + "on a take in StageView. Leave take out for the most recent one.",
             properties: ["take": string("The script's title, or the take's file name (or part of either).")],
             readOnly: true, idempotent: true),

        // Prompter
        tool("list_scripts", "List scripts",
             "The scripts in the script folder (title, id, words, minutes, takes), and which one is open.",
             readOnly: true),
        tool("load_script", "Load script",
             "Open a script from the script folder in the prompter, by its title or id (from list_scripts). "
                + "Close matches are accepted; when several scripts match, nothing is loaded and the candidates "
                + "are returned so you can ask which one.",
             properties: ["script": string("The script's title (or part of it) or its id.")],
             required: ["script"], idempotent: true),
        tool("rehearse", "Rehearse",
             "Start or pause the prompter without recording (voice following or timed scrolling, as set in StageView).",
             properties: ["action": enumeration("start to roll the prompter, pause to stop it where it is.", ["start", "pause"])],
             required: ["action"], idempotent: true),
        tool("restart_script", "Restart script", "Put the prompter back to the top of the script.", idempotent: true),
        tool("show_prompter", "Show prompter", "Show the prompter on the prompter screen.", idempotent: true),
        tool("hide_prompter", "Hide prompter", "Hide the prompter from the prompter screen.", idempotent: true),
        tool("set_prompter_click_through", "Set prompter click-through",
             "Let clicks pass through the see-through prompter to the window behind it (on), or not (off).",
             properties: ["on": boolean("true for click-through on, false for off.")], required: ["on"], idempotent: true),

        // Backdrop
        tool("list_backgrounds", "List backgrounds",
             "The backgrounds in the library (name, id, image or video) and which one is live on the backdrop.",
             readOnly: true),
        tool("go_live", "Go live",
             "Put a background live on the backdrop screen, by its name or id (from list_backgrounds). Close "
                + "matches are accepted; when several match, nothing changes and the candidates are returned.",
             properties: ["background": string("The background's name (or part of it) or its id.")],
             required: ["background"], idempotent: true),
        tool("next_background", "Next background", "Put the next background in the library live."),
        tool("previous_background", "Previous background", "Put the previous background in the library live."),
        tool("blackout", "Blackout",
             "Black out the backdrop screen (on), or bring back what was live (off). What's live stays ready.",
             properties: ["on": boolean("true to black out, false to bring the picture back.")], required: ["on"],
             idempotent: true),
        tool("clear_backdrop", "Clear backdrop", "Take the background off the backdrop: nothing is live afterwards.",
             idempotent: true),

        // Slides
        tool("next_slide", "Next slide", "Go to the next slide of the open deck."),
        tool("previous_slide", "Previous slide", "Go to the previous slide of the open deck."),

        // Look
        tool("set_look", "Set look",
             "Apply a software look to the camera picture (also while recording, with a short fade), or turn it off.",
             properties: ["look": enumeration("The look.", looks)], required: ["look"], idempotent: true),

        // Lower third
        tool("show_lower_third", "Show lower third",
             "Show the lower third (name and title graphic). Give a title and subtitle to change the text first; "
                + "leave them out to show what's already there.",
             properties: ["title": string("The first line, usually a name."),
                          "subtitle": string("The second line, usually a role or topic.")],
             idempotent: true),
        tool("hide_lower_third", "Hide lower third", "Hide the lower third.", idempotent: true),

        // Web overlays
        tool("set_overlay", "Set web overlay",
             "Turn one web overlay (a browser source such as VOCA captions) on or off, by its name as shown in "
                + "Settings → Overlays. Turning one on also turns web overlays on.",
             properties: ["name": string("The overlay's name."), "on": boolean("true to show it, false to hide it.")],
             required: ["name", "on"], idempotent: true),
        tool("set_all_overlays", "Set all web overlays", "Show (on) or hide (off) every web overlay at once.",
             properties: ["on": boolean("true to show web overlays, false to hide them.")], required: ["on"],
             idempotent: true),

        // PodGlue
        tool("list_episodes", "List PodGlue episodes",
             "Episodes of a PodGlue show (newest first), with their stage. Needs StageView signed in to PodGlue.",
             properties: ["show": string("The show's name or id. Leave out for the show chosen in StageView."),
                          "stage": enumeration("Only episodes at this stage.", stages),
                          "query": string("Only episodes whose title contains this.")],
             readOnly: true, openWorld: true),
        tool("load_episode_script", "Load episode script",
             "Open a PodGlue episode's script in the prompter (and its guest in the lower third), by the episode's "
                + "id or title. Recordings made while it's open can be sent to that episode.",
             properties: ["episode": string("The episode's id or title (or part of it)."),
                          "show": string("The show to look in, by name or id. Leave out for the show chosen in StageView.")],
             required: ["episode"], idempotent: true, openWorld: true),
        tool("send_take_to_podglue", "Send take to PodGlue",
             "Upload the last recording to the PodGlue episode it was recorded for, attach it as a take, and move "
                + "the episode on. This sends the video off this Mac, so ask the person first and pass confirm: true "
                + "only once they've said yes.",
             properties: ["confirm": boolean("Must be true: the person has agreed to send the take.")],
             required: ["confirm"], openWorld: true),
    ]

    public static func tool(named name: String) -> AgentTool? { tools.first { $0.name == name } }

    // MARK: Schema helpers

    static func tool(_ name: String, _ title: String, _ description: String,
                     properties: [String: JSONValue] = [:], required: [String] = [],
                     readOnly: Bool = false, idempotent: Bool = false, openWorld: Bool = false) -> AgentTool {
        var schema: [String: JSONValue] = [
            "type": "object",
            "properties": .object(properties),
            "additionalProperties": false,
        ]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        return AgentTool(name: name, title: title, description: description, inputSchema: .object(schema),
                         readOnly: readOnly, idempotent: idempotent || readOnly, openWorld: openWorld)
    }

    static func string(_ description: String) -> JSONValue {
        ["type": "string", "description": .string(description)]
    }

    static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }

    static func enumeration(_ description: String, _ values: [String]) -> JSONValue {
        ["type": "string", "description": .string(description), "enum": .array(values.map(JSONValue.string))]
    }

    // MARK: Checking arguments

    /// Why `arguments` don't fit the tool's schema, or nil. Covers what the catalog uses: an
    /// object with string, boolean and enum properties, required ones, and no others.
    public static func problem(with arguments: JSONValue, for tool: AgentTool) -> String? {
        guard let given = arguments.objectValue else { return "arguments must be an object" }
        let properties = tool.inputSchema["properties"]?.objectValue ?? [:]
        let required = tool.inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        for name in required where given[name] == nil || given[name] == .null {
            return "\(tool.name) needs \"\(name)\""
        }
        for (name, value) in given.sorted(by: { $0.key < $1.key }) {
            guard let property = properties[name] else {
                let known = properties.keys.sorted()
                return "\(tool.name) has no argument \"\(name)\"" + (known.isEmpty ? " (it takes none)" : "; it takes \(known.joined(separator: ", "))")
            }
            if value == .null, !required.contains(name) { continue }
            switch property["type"]?.stringValue {
            case "string":
                guard let text = value.stringValue else { return "\"\(name)\" must be a string" }
                if let allowed = property["enum"]?.arrayValue?.compactMap(\.stringValue), !allowed.contains(text) {
                    return "\"\(name)\" must be one of \(allowed.joined(separator: ", "))"
                }
            case "boolean":
                guard value.boolValue != nil else { return "\"\(name)\" must be true or false" }
            default:
                break
            }
        }
        return nil
    }
}
