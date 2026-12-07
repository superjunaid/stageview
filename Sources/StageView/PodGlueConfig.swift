import Foundation

/// Where PodGlue lives and who StageView is to it. StageView only talks to PodGlue once a client
/// id is set (Info.plist key `PodGlueClientID`); until then everything PodGlue stays hidden and
/// no network call is made.
struct PodGlueConfig: Equatable {
    /// `https://api.podglue.com`
    var baseURL: URL
    /// The client id PodGlue registered for StageView. Empty means "not set up yet".
    var clientID: String
    /// Where PodGlue sends the browser back after sign-in (Info.plist `PodGlueRedirectURI`).
    var redirectURI = PodGlueConfig.defaultRedirectURI
    /// Just `email`: production signs tokens with HS256, where asking for `openid` (an ID token)
    /// fails. The account email is read from the access token instead. What StageView may do in
    /// PodGlue (shows, episodes, uploads) is chosen on the consent page and kept with the grant.
    var scopes = "email"

    static let defaultBaseURL = URL(string: "https://api.podglue.com")!
    static let apiPath = "/functions/v1/api-v1/v1"
    /// The app's own URL scheme (registered in Info.plist).
    static let callbackScheme = "stageview"
    static let defaultRedirectURI = "stageview://oauth/callback"

    /// The app's own settings, from its Info.plist.
    static let current = PodGlueConfig(bundle: .main)

    init(baseURL: URL = PodGlueConfig.defaultBaseURL, clientID: String, redirectURI: String = PodGlueConfig.defaultRedirectURI) {
        self.baseURL = baseURL
        self.clientID = clientID
        self.redirectURI = redirectURI
    }

    init(bundle: Bundle) {
        let id = (bundle.object(forInfoDictionaryKey: "PodGlueClientID") as? String) ?? ""
        let base = (bundle.object(forInfoDictionaryKey: "PodGlueBaseURL") as? String).flatMap(URL.init(string:))
        let redirect = ((bundle.object(forInfoDictionaryKey: "PodGlueRedirectURI") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(baseURL: base ?? Self.defaultBaseURL, clientID: id.trimmingCharacters(in: .whitespacesAndNewlines),
                  redirectURI: redirect.isEmpty ? Self.defaultRedirectURI : redirect)
    }

    var isConfigured: Bool { !clientID.isEmpty }

    /// The redirect's scheme: what the sign-in window waits for.
    var redirectScheme: String { URL(string: redirectURI)?.scheme ?? Self.callbackScheme }

    var apiBaseURL: URL { baseURL.appendingPathComponent(Self.apiPath) }
    var authorizeURL: URL { baseURL.appendingPathComponent("/auth/v1/oauth/authorize") }
    var tokenURL: URL { baseURL.appendingPathComponent("/auth/v1/oauth/token") }
}
