import Foundation

// MARK: - Models (PodGlue API v1)

/// The board stages, in order. Labels are what PodGlue's board calls them.
enum PodGlueStage: String, Codable, CaseIterable {
    case idea, pre_production, recorded, editing, ready, published

    var label: String {
        switch self {
        case .idea: "Idea Bank"
        case .pre_production: "Pre-Production"
        case .recorded: "In Studio"
        case .editing: "Post-Prod"
        case .ready: "Ready for Launch"
        case .published: "Live Distribution"
        }
    }

    var order: Int { Self.allCases.firstIndex(of: self)! }

    static func label(for raw: String) -> String { PodGlueStage(rawValue: raw)?.label ?? raw }
}

struct PodGlueShow: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let thumbnailUrl: String?
}

struct PodGlueEpisodeSummary: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let seasonNumber: Int?
    let episodeNumber: Int?
    let stage: String
    let guestId: String?

    /// "S2 E5", "E5", or nothing.
    var number: String? {
        switch (seasonNumber, episodeNumber) {
        case let (season?, episode?): "S\(season) E\(episode)"
        case let (nil, episode?): "E\(episode)"
        default: nil
        }
    }
}

/// `GET /v1/shows/{show}/episodes`: newest first, `nextOffset` nil on the last page.
struct PodGlueEpisodePage: Codable, Equatable {
    let episodes: [PodGlueEpisodeSummary]
    let nextOffset: Int?
}

struct PodGlueEpisode: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    var stage: String
    let guestId: String?
    let showId: String
    // Newer fields: optional, so an older reply still reads.
    var seasonNumber: Int?
    var episodeNumber: Int?
    /// The episode's description, as plain text.
    var notes: String?
    var hasVideo: Bool?
    var transcription: PodGlueTranscription?
    /// The episode's page in PodGlue.
    var appUrl: String?
}

/// The episode's transcription: `none`, `pending`, `processing`, `ready`, `error` or `skipped`.
struct PodGlueTranscription: Codable, Hashable {
    let status: String
    let error: String?
}

/// One of an episode's takes in PodGlue (`GET /v1/episodes/{id}/takes`, newest first).
struct PodGlueTake: Codable, Identifiable, Hashable {
    let id: String
    /// `video` or `audio`.
    let kind: String
    let durationSeconds: Double?
    let createdAt: String
    /// It's the episode's video (or audio) now.
    var inUse: Bool?
    /// A finished cut, listed apart from raw takes.
    var finished: Bool?
    /// `vertical`, `horizontal` or `square`, for a finished cut.
    var variant: String?

    /// PodGlue's timestamps come with anything from no fraction to microseconds.
    var created: Date? {
        let whole = createdAt.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: whole)
    }
}

/// `GET /v1/episodes/{id}/takes/{takeId}`: where a take got to after Send.
struct PodGlueTakeStatus: Decodable, Equatable {
    struct Episode: Decodable, Equatable {
        let id: String
        let stage: String?
        let transcription: PodGlueTranscription?
        let appUrl: String?
    }
    let take: PodGlueTake
    /// `uploaded`, `transcribing`, `ready`, `failed` or `not_started`.
    let progress: String
    /// With `not_started`: `not_owner`, `budget`, `skipped`, or nil when it can just be started.
    let notStartedReason: String?
    let episode: Episode
}

/// `POST /v1/episodes/{id}/choose-take`
struct PodGlueChosenTake: Decodable, Equatable {
    let take: PodGlueTake
    /// `video_chosen` or `already_chosen`.
    let outcome: String
    let stage: String?
    let transcription: String?
    let transcriptionReason: String?
}

/// `GET /v1/episodes/{id}/script`
struct PodGlueEpisodeScript: Codable, Equatable {
    struct Block: Codable, Equatable {
        enum Tone: String, Codable { case script, reference }
        let tone: Tone
        let cue: String?
        let text: String

        init(tone: Tone, cue: String? = nil, text: String) {
            self.tone = tone
            self.cue = cue
            self.text = text
        }
    }

    struct Section: Codable, Equatable {
        let title: String
        let blocks: [Block]
    }

    let title: String
    /// `recording_script` or `blueprint`.
    let source: String
    let sections: [Section]
    /// Names this version of the script; saving an edit sends it back, so a change made in
    /// PodGlue meanwhile is noticed (`409 script_changed`).
    var version: String?

    /// The version to send for an episode that has no script yet.
    static let newVersion = "new"

    /// The sections as PodGlue stores them: trimmed, without empty blocks and sections.
    static func stored(_ sections: [Section]) -> [Section] {
        sections.compactMap { section in
            let blocks = section.blocks.compactMap { block -> Block? in
                let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let cue = block.cue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return text.isEmpty ? nil : Block(tone: block.tone, cue: cue.isEmpty ? nil : cue, text: text)
            }
            return blocks.isEmpty ? nil
                : Section(title: section.title.trimmingCharacters(in: .whitespacesAndNewlines), blocks: blocks)
        }
    }
}

/// `PUT /v1/episodes/{id}/script`: saved, or refused because the script changed in PodGlue since
/// it was read (`current` is nil when it was removed).
enum PodGlueScriptSave: Equatable {
    case saved(PodGlueEpisodeScript)
    case changed(current: PodGlueEpisodeScript?)
}

struct PodGlueGuestCard: Codable, Equatable {
    let id: String
    let name: String
    let headline: String?
    let bio: String?
    let avatarUrl: String?
    /// What PodGlue says to put in the lower third (the subtitle falls back to the business name).
    var lowerThird: LowerThird?

    struct LowerThird: Codable, Equatable {
        let name: String
        let subtitle: String?
    }
}

struct PodGlueUploadCreated: Codable, Equatable {
    let uploadId: String
    let partSize: Int
}

struct PodGlueSignedPart: Codable, Equatable {
    let number: Int
    let url: URL
}

struct PodGlueUploadedPart: Codable, Equatable {
    let number: Int
    let etag: String
}

/// `POST /v1/episodes/{id}/takes`: the take (only its id is read), the episode's stage, and
/// whether its transcript started.
struct PodGlueAttachedTake: Decodable, Equatable {
    struct Take: Decodable, Equatable {
        let id: String?
    }
    let take: Take?
    let stage: String
    /// `queued`, `not_needed`, `not_queued` or `failed`.
    let transcription: String?
    /// With `not_queued`: `not_owner` or `budget`.
    let transcriptionReason: String?
    /// `video_attached` (it's the episode's video), `video_kept` (the episode already had one, so
    /// the take is only listed), and others for audio and finished cuts.
    var outcome: String?
}

// MARK: - Errors

enum PodGlueError: LocalizedError, Equatable {
    /// PodGlue's error shape: `{ "error": { "code", "message" } }`, with the reply's `x-request-id`.
    case api(status: Int, code: String, message: String, requestID: String? = nil)
    /// PodGlue no longer accepts StageView's grant (`403 grant_revoked` or `no_grant`): tokens are cleared.
    case signedOut
    case notSignedIn
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .api(_, _, let message, _): message
        case .signedOut: "You're signed out of PodGlue. Sign in again in Settings, PodGlue."
        case .notSignedIn: "Sign in to PodGlue first (Settings, PodGlue)."
        case .badResponse(let detail): "PodGlue sent back something unexpected (\(detail))."
        }
    }

    var status: Int? {
        if case .api(let status, _, _, _) = self { return status }
        return nil
    }

    var requestID: String? {
        if case .api(_, _, _, let id) = self { return id }
        return nil
    }

    var code: String? {
        if case .api(_, let code, _, _) = self { return code }
        return nil
    }
}

// MARK: - Client

/// Hands out a current access token, refreshing it when asked or when it's about to expire.
protocol PodGlueTokenProvider: AnyObject {
    func accessToken(forceRefresh: Bool) async throws -> String
    /// PodGlue says the grant is gone: forget the tokens and show the person as signed out.
    func signInEnded() async
}

/// Every endpoint StageView uses, as plain async calls. A `401 invalid_token` refreshes the token
/// once and retries; a `403 grant_revoked` or `no_grant` signs StageView out of PodGlue.
final class PodGlueAPI {
    let config: PodGlueConfig
    let session: URLSession
    let tokens: PodGlueTokenProvider?

    init(config: PodGlueConfig, session: URLSession = .shared, tokens: PodGlueTokenProvider?) {
        self.config = config
        self.session = session
        self.tokens = tokens
    }

    // Reads

    func shows() async throws -> [PodGlueShow] {
        struct Reply: Decodable { let shows: [PodGlueShow] }
        return try await send("GET", "shows", as: Reply.self).shows
    }

    /// One page of a show's episodes, newest first. `nextOffset` is nil on the last page.
    func episodes(show: String, stage: String? = nil, query: String? = nil,
                  limit: Int? = nil, offset: Int? = nil) async throws -> PodGlueEpisodePage {
        var items: [URLQueryItem] = []
        if let stage, !stage.isEmpty { items.append(URLQueryItem(name: "stage", value: stage)) }
        if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let limit { items.append(URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))) }
        if let offset, offset > 0 { items.append(URLQueryItem(name: "offset", value: String(offset))) }
        return try await send("GET", "shows/\(Self.segment(show))/episodes", query: items, as: PodGlueEpisodePage.self)
    }

    func episode(_ id: String) async throws -> PodGlueEpisode {
        struct Reply: Decodable { let episode: PodGlueEpisode }
        return try await send("GET", "episodes/\(Self.segment(id))", as: Reply.self).episode
    }

    /// nil when the episode has no script yet (`404 script_not_found`).
    func script(episode id: String) async throws -> PodGlueEpisodeScript? {
        do {
            return try await send("GET", "episodes/\(Self.segment(id))/script", as: PodGlueEpisodeScript.self)
        } catch let error as PodGlueError where error.code == "script_not_found" {
            return nil
        }
    }

    func guest(_ id: String) async throws -> PodGlueGuestCard {
        try await send("GET", "guests/\(Self.segment(id))", as: PodGlueGuestCard.self)
    }

    func takes(episode id: String) async throws -> [PodGlueTake] {
        struct Reply: Decodable { let takes: [PodGlueTake] }
        return try await send("GET", "episodes/\(Self.segment(id))/takes", as: Reply.self).takes
    }

    func takeStatus(episode id: String, take: String) async throws -> PodGlueTakeStatus {
        try await send("GET", "episodes/\(Self.segment(id))/takes/\(Self.segment(take))", as: PodGlueTakeStatus.self)
    }

    // Writes

    /// Makes a take the episode's video, replacing the one it has. `409 episode_changed` when the
    /// episode's video changed meanwhile.
    func chooseTake(episode id: String, take: String) async throws -> PodGlueChosenTake {
        struct Body: Encodable { let takeId: String }
        return try await send("POST", "episodes/\(Self.segment(id))/choose-take", body: Body(takeId: take), as: PodGlueChosenTake.self)
    }

    func setStage(episode id: String, to stage: PodGlueStage) async throws -> String {
        struct Body: Encodable { let stage: String }
        struct Reply: Decodable { let stage: String }
        return try await send("PATCH", "episodes/\(Self.segment(id))/stage", body: Body(stage: stage.rawValue), as: Reply.self).stage
    }

    /// Saves an edited script over the version it was read at. `title` is only sent when the
    /// script has one of its own (otherwise it goes by the episode's).
    func saveScript(episode id: String, version: String, title: String?,
                    sections: [PodGlueEpisodeScript.Section]) async throws -> PodGlueScriptSave {
        struct Body: Encodable { let version: String; let title: String?; let sections: [PodGlueEpisodeScript.Section] }
        struct Changed: Decodable {
            struct Body: Decodable { let code: String; let currentScript: PodGlueEpisodeScript? }
            let error: Body
        }
        let (data, response) = try await exchange("PUT", "episodes/\(Self.segment(id))/script",
                                                  body: Body(version: version, title: title, sections: sections))
        if response.statusCode == 409, let changed = try? JSONDecoder().decode(Changed.self, from: data),
           changed.error.code == "script_changed" {
            return .changed(current: changed.error.currentScript)
        }
        try await check(response, data, "PUT", "episodes/script")
        return .saved(try decode(data, "PUT episodes/script"))
    }

    /// `GET /v1/finishing-preset`, as sent: `FinishingPreset.read` checks it.
    func finishingPreset() async throws -> Data {
        let (data, response) = try await exchange("GET", "finishing-preset", body: Optional<NoBody>.none)
        try await check(response, data, "GET", "finishing-preset")
        return data
    }

    func createUpload(episode: String, filename: String, size: Int64, kind: String) async throws -> PodGlueUploadCreated {
        struct Body: Encodable { let episodeId: String; let filename: String; let size: Int64; let kind: String }
        return try await send("POST", "uploads", body: Body(episodeId: episode, filename: filename, size: size, kind: kind),
                              as: PodGlueUploadCreated.self)
    }

    func signParts(upload id: String, numbers: [Int]) async throws -> [PodGlueSignedPart] {
        struct Body: Encodable { let numbers: [Int] }
        struct Reply: Decodable { let parts: [PodGlueSignedPart] }
        return try await send("POST", "uploads/\(Self.segment(id))/parts", body: Body(numbers: numbers), as: Reply.self).parts
    }

    func listParts(upload id: String) async throws -> [PodGlueUploadedPart] {
        struct Reply: Decodable { let parts: [PodGlueUploadedPart] }
        return try await send("GET", "uploads/\(Self.segment(id))/parts", as: Reply.self).parts
    }

    func completeUpload(_ id: String, parts: [PodGlueUploadedPart]) async throws -> String {
        struct Body: Encodable { let parts: [PodGlueUploadedPart] }
        struct Reply: Decodable { let mediaUrl: String }
        return try await send("POST", "uploads/\(Self.segment(id))/complete", body: Body(parts: parts), as: Reply.self).mediaUrl
    }

    /// `finished` marks a finished cut, listed apart from raw takes, with its shape (`horizontal`,
    /// `vertical`) and its captions (.srt text). They're left out for a raw take.
    func attachTake(episode id: String, upload: String, kind: String, durationSeconds: Int, finished: Bool = false,
                    variant: String? = nil, captions: String? = nil) async throws -> PodGlueAttachedTake {
        struct Body: Encodable {
            let uploadId: String, kind: String, durationSeconds: Int, source: String
            let finished: Bool?, variant: String?, captions: String?
        }
        return try await send("POST", "episodes/\(Self.segment(id))/takes",
                              body: Body(uploadId: upload, kind: kind, durationSeconds: durationSeconds, source: "stageview",
                                         finished: finished ? true : nil, variant: finished ? variant : nil,
                                         captions: finished ? captions : nil),
                              as: PodGlueAttachedTake.self)
    }

    // MARK: Plumbing

    private struct NoBody: Encodable {}

    private func send<Reply: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [],
                                        as: Reply.Type) async throws -> Reply {
        try await send(method, path, query: query, body: Optional<NoBody>.none, as: Reply.self)
    }

    private func send<Body: Encodable, Reply: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [],
                                                         body: Body?, as: Reply.Type) async throws -> Reply {
        let (data, response) = try await exchange(method, path, query: query, body: body)
        try await check(response, data, method, path)
        return try decode(data, "\(method) \(path)")
    }

    /// One request and its reply, whatever the status, with the token refreshed once if it ran out.
    private func exchange<Body: Encodable>(_ method: String, _ path: String, query: [URLQueryItem] = [],
                                           body: Body?) async throws -> (Data, HTTPURLResponse) {
        guard let tokens else { throw PodGlueError.notSignedIn }
        var request = URLRequest(url: url(path, query: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        var (data, response) = try await perform(request, token: try await tokens.accessToken(forceRefresh: false))
        if response.statusCode == 401, Self.error(response: response, data: data).code == "invalid_token" {
            (data, response) = try await perform(request, token: try await tokens.accessToken(forceRefresh: true))
        }
        return (data, response)
    }

    /// Throws PodGlue's error for anything but a success; a grant that's gone signs StageView out.
    private func check(_ response: HTTPURLResponse, _ data: Data, _ method: String, _ path: String) async throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        let error = Self.error(response: response, data: data)
        NSLog("PodGlue %@ %@ failed: %d %@ (request %@)", method, path, response.statusCode,
              error.code ?? "", error.requestID ?? "none")
        if response.statusCode == 403, error.code == "grant_revoked" || error.code == "no_grant" {
            await tokens?.signInEnded()
            throw PodGlueError.signedOut
        }
        throw error
    }

    private func decode<Reply: Decodable>(_ data: Data, _ what: String) throws -> Reply {
        do {
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw PodGlueError.badResponse("\(what): \(error)")
        }
    }

    private func perform(_ request: URLRequest, token: String) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PodGlueError.badResponse("not HTTP") }
        return (data, http)
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        // Path segments are already escaped, so build the string rather than appendingPathComponent.
        var components = URLComponents(string: config.apiBaseURL.absoluteString + "/" + path)!
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    static func segment(_ id: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    /// StageView's own words for refusals a host can act on.
    static let plainMessages = [
        "too_large": "This recording is too big for PodGlue.",
        "unsupported_type": "PodGlue can't take this kind of file.",
        "workspace_type_not_supported": "This show's workspace can't take recordings from StageView yet.",
    ]

    static func error(response: HTTPURLResponse, data: Data) -> PodGlueError {
        error(status: response.statusCode, data: data, requestID: response.value(forHTTPHeaderField: "x-request-id"))
    }

    static func error(status: Int, data: Data, requestID: String? = nil) -> PodGlueError {
        struct Envelope: Decodable {
            struct Body: Decodable { let code: String; let message: String }
            let error: Body
        }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            let code = envelope.error.code
            return .api(status: status, code: code, message: plainMessages[code] ?? envelope.error.message, requestID: requestID)
        }
        let fallback: String = switch status {
        case 401: "Your PodGlue sign-in has ended. Sign in again."
        case 403: "PodGlue didn't allow that. Check which shows StageView can reach."
        case 404: "Not found in PodGlue."
        case 500...: "PodGlue had a problem. Try again in a moment."
        default: "PodGlue said no (error \(status))."
        }
        return .api(status: status, code: "http_\(status)", message: fallback, requestID: requestID)
    }
}
