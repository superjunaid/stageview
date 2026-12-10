import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Security

// MARK: - PKCE

/// Proof Key for Code Exchange (RFC 7636), S256: a random verifier StageView keeps, and its
/// SHA-256 hash (the challenge) that goes in the sign-in link.
struct PKCE: Equatable {
    let verifier: String
    let challenge: String
    let method = "S256"

    init(verifier: String) {
        self.verifier = verifier
        challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 32 random bytes, base64url: 43 characters, inside the 43...128 the spec allows.
    static func generate() -> PKCE { PKCE(verifier: randomString(bytes: 32)) }

    static func randomString(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "No secure random bytes")
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Tokens

struct PodGlueTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
    /// For the Settings tab only; read from the token, never trusted for anything else.
    var email: String?

    func expiresSoon(now: Date = .now, margin: TimeInterval = 60) -> Bool {
        expiresAt.timeIntervalSince(now) < margin
    }
}

/// The token endpoint's reply (`/auth/v1/oauth/token`).
struct OAuthTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Double?
    let token_type: String?

    func tokens(now: Date = .now, keeping oldRefresh: String? = nil) -> PodGlueTokens {
        PodGlueTokens(accessToken: access_token,
                      refreshToken: refresh_token ?? oldRefresh,
                      expiresAt: now.addingTimeInterval(expires_in ?? 3600),
                      email: JWT.claim("email", in: access_token))
    }
}

enum JWT {
    /// A claim from a JWT's payload, without checking the signature (display only).
    static func claim(_ name: String, in token: String?) -> String? {
        guard let token else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object[name] as? String
    }
}

/// Where tokens are kept. The app uses the Keychain; tests use memory.
protocol PodGlueTokenStore: AnyObject {
    func load() -> PodGlueTokens?
    func save(_ tokens: PodGlueTokens)
    func clear()
}

/// A generic password in the login keychain, service `com.podglue.stageview.podglue`.
final class KeychainTokenStore: PodGlueTokenStore {
    static let service = "com.podglue.stageview.podglue"
    let account: String

    init(account: String = "oauth") { self.account = account }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account]
    }

    func load() -> PodGlueTokens? {
        var query = self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? Self.decoder.decode(PodGlueTokens.self, from: data)
    }

    func save(_ tokens: PodGlueTokens) {
        guard let data = try? Self.encoder.encode(tokens) else { return }
        let update = [kSecValueData as String: data] as CFDictionary
        let updated = SecItemUpdate(query as CFDictionary, update)
        if updated == errSecSuccess { return }
        // Any failure other than "not there yet" (an item another build of StageView wrote, a
        // changed access rule) would leave the old refresh token in the Keychain. PodGlue rotates
        // refresh tokens, so that old one stops working and the next refresh, about an hour on,
        // signs you out (POD-2211). Replace the item instead of keeping a stale token.
        if updated != errSecItemNotFound { SecItemDelete(query as CFDictionary) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = "StageView: PodGlue sign-in"
        let added = SecItemAdd(add as CFDictionary, nil)
        if added != errSecSuccess {
            NSLog("StageView: couldn't save the PodGlue sign-in to the Keychain (update %d, add %d)", updated, added)
        }
    }

    func clear() { SecItemDelete(query as CFDictionary) }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

final class MemoryTokenStore: PodGlueTokenStore {
    var tokens: PodGlueTokens?
    init(_ tokens: PodGlueTokens? = nil) { self.tokens = tokens }
    func load() -> PodGlueTokens? { tokens }
    func save(_ tokens: PodGlueTokens) { self.tokens = tokens }
    func clear() { tokens = nil }
}

// MARK: - OAuth client

/// Authorization code + PKCE against PodGlue's OAuth server (a public client: no secret).
struct PodGlueOAuth {
    let config: PodGlueConfig
    var session: URLSession = .shared

    enum Failure: LocalizedError, Equatable {
        case cancelled
        case badCallback
        case stateMismatch
        case denied(String)
        case refused(status: Int, message: String)
        /// The refresh token no longer works (signed out elsewhere, or access revoked).
        case expired

        var errorDescription: String? {
            switch self {
            case .cancelled: "Sign in was cancelled."
            case .badCallback, .stateMismatch: "PodGlue sent back something StageView didn't expect. Try again."
            case .denied(let reason): "PodGlue didn't allow it: \(reason)"
            case .refused(_, let message): "PodGlue couldn't sign you in: \(message)"
            case .expired: "Your PodGlue sign-in has ended. Sign in again."
            }
        }
    }

    func authorizeURL(pkce: PKCE, state: String) -> URL {
        var components = URLComponents(url: config.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "scope", value: config.scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: pkce.method),
        ]
        return components.url!
    }

    /// The code from `stageview://oauth/callback?code=…&state=…`, after checking the state.
    func code(fromCallback url: URL, expectedState: String) throws -> String {
        guard url.scheme == config.redirectScheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { throw Failure.badCallback }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            if error == "access_denied" { throw Failure.cancelled }
            throw Failure.denied(value("error_description") ?? error)
        }
        guard value("state") == expectedState else { throw Failure.stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw Failure.badCallback }
        return code
    }

    func exchange(code: String, verifier: String, now: Date = .now) async throws -> PodGlueTokens {
        try await token([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": config.redirectURI,
            "client_id": config.clientID,
            "code_verifier": verifier,
        ]).tokens(now: now)
    }

    func refresh(_ tokens: PodGlueTokens, now: Date = .now) async throws -> PodGlueTokens {
        guard let refreshToken = tokens.refreshToken else { throw Failure.expired }
        var fresh = try await token([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": config.clientID,
        ]).tokens(now: now, keeping: refreshToken)
        if fresh.email == nil { fresh.email = tokens.email }
        return fresh
    }

    private func token(_ form: [String: String]) async throws -> OAuthTokenResponse {
        var request = URLRequest(url: config.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.formEncode(form).data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = body?["error"] as? String
            if form["grant_type"] == "refresh_token", status == 400 || status == 401 || code == "invalid_grant" {
                throw Failure.expired
            }
            let message = (body?["error_description"] as? String) ?? (body?["msg"] as? String) ?? code ?? "error \(status)"
            throw Failure.refused(status: status, message: message)
        }
        return try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
    }

    static func formEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.keys.sorted().map { key in
            "\(key)=\(form[key]!.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
    }
}

// MARK: - Browser sign-in

/// Opens PodGlue's sign-in and consent page in a browser sheet and waits for the redirect.
final class PodGlueBrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    @MainActor
    func start(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let completion: (URL?, Error?) -> Void = { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: PodGlueOAuth.Failure.cancelled)
                } else {
                    continuation.resume(throwing: error ?? PodGlueOAuth.Failure.badCallback)
                }
            }
            let session: ASWebAuthenticationSession
            if #available(macOS 14.4, *) {
                session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme),
                                                     completionHandler: completion)
            } else {
                session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme,
                                                     completionHandler: completion)
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() {
                continuation.resume(throwing: PodGlueOAuth.Failure.badCallback)
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // Web overlays keep invisible, off-screen windows open; prefer a real one.
        NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeKey } ?? NSApp.windows.first { $0.isVisible } ?? NSWindow()
    }
}
