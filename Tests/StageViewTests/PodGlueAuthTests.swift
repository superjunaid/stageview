import XCTest
@testable import StageView

final class PodGlueAuthTests: XCTestCase {
    // MARK: PKCE

    func testChallengeIsBase64URLSHA256OfVerifier() {
        // Expected value from: printf '%s' <verifier> | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '='
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mJ92K9CRA3ckQvW1TYHgAGeY1cWwy8")
        XCTAssertEqual(pkce.challenge, "o0LPQ9B8Chxr90BskSazSIhWm30QjoJPdtnBz_J787w")
        XCTAssertEqual(pkce.method, "S256")
    }

    func testGeneratedVerifierIsLongEnoughAndURLSafe() {
        let a = PKCE.generate(), b = PKCE.generate()
        XCTAssertNotEqual(a.verifier, b.verifier)
        XCTAssertTrue((43...128).contains(a.verifier.count))
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        XCTAssertTrue(a.verifier.unicodeScalars.allSatisfy(allowed.contains))
        XCTAssertTrue(a.challenge.unicodeScalars.allSatisfy(allowed.contains))
        XCTAssertEqual(PKCE(verifier: a.verifier).challenge, a.challenge)
    }

    // MARK: Configuration

    func testConfigurationURLsAndEmptyClientID() {
        let config = PodGlueConfig(clientID: "")
        XCTAssertFalse(config.isConfigured)
        XCTAssertEqual(config.apiBaseURL.absoluteString, "https://api.podglue.com/functions/v1/api-v1/v1")
        XCTAssertEqual(config.tokenURL.absoluteString, "https://api.podglue.com/auth/v1/oauth/token")
        XCTAssertEqual(config.authorizeURL.absoluteString, "https://api.podglue.com/auth/v1/oauth/authorize")
        XCTAssertEqual(config.redirectURI, "stageview://oauth/callback")
        XCTAssertTrue(PodGlueConfig(clientID: "abc").isConfigured)
    }

    /// The shipped Info.plist carries StageView's registered PodGlue client id.
    func testShippedInfoPlistHasPodGlueClient() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("App/Info.plist")
        let dict = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertEqual(dict["PodGlueClientID"] as? String, "3f61a968-69ae-4efe-80b4-c6010498694f")
        XCTAssertEqual(dict["PodGlueRedirectURI"] as? String, "stageview://oauth/callback")
        let types = try XCTUnwrap(dict["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertTrue(types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("stageview") == true })
    }

    // MARK: Authorize and callback

    func testAuthorizeURLCarriesPKCEAndState() throws {
        let oauth = PodGlueOAuth(config: testConfig)
        let pkce = PKCE(verifier: "dBjftJeZ4CVP-mJ92K9CRA3ckQvW1TYHgAGeY1cWwy8")
        let url = oauth.authorizeURL(pkce: pkce, state: "st4te")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "api.example.test")
        XCTAssertEqual(components.path, "/auth/v1/oauth/authorize")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["client_id"], "stageview-test")
        XCTAssertEqual(query["redirect_uri"], "stageview://oauth/callback")
        XCTAssertEqual(query["state"], "st4te")
        XCTAssertEqual(query["scope"], "email", "no openid: ID tokens fail with HS256-signed projects")
        XCTAssertEqual(query["code_challenge"], "o0LPQ9B8Chxr90BskSazSIhWm30QjoJPdtnBz_J787w")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertNil(query["code_verifier"], "the verifier never leaves StageView before the token exchange")
    }

    func testRedirectURIComesFromConfiguration() async throws {
        let loopback = PodGlueConfig(baseURL: testConfig.baseURL, clientID: "c", redirectURI: "http://127.0.0.1:53682/callback")
        let oauth = PodGlueOAuth(config: loopback, session: MockHTTP.session)
        let url = oauth.authorizeURL(pkce: .generate(), state: "s")
        XCTAssertTrue(url.absoluteString.contains("redirect_uri=http://127.0.0.1:53682/callback"))
        XCTAssertEqual(loopback.redirectScheme, "http")
        XCTAssertEqual(try oauth.code(fromCallback: URL(string: "http://127.0.0.1:53682/callback?code=x&state=s")!, expectedState: "s"), "x")
        MockHTTP.reset { _ in .json(["access_token": "a", "expires_in": 60]) }
        _ = try await oauth.exchange(code: "x", verifier: "v")
        XCTAssertEqual(MockHTTP.requests.first?.form["redirect_uri"], "http://127.0.0.1:53682/callback")
        XCTAssertEqual(testConfig.redirectURI, "stageview://oauth/callback", "default")
    }

    func testEmailComesFromAccessTokenAndMayBeMissing() async throws {
        MockHTTP.reset { _ in .json(["access_token": fakeJWT(["sub": "u1"]), "expires_in": 60,
                                     "id_token": fakeJWT(["email": "ignored@example.com"])]) }
        let tokens = try await PodGlueOAuth(config: testConfig, session: MockHTTP.session).exchange(code: "c", verifier: "v")
        XCTAssertNil(tokens.email, "no claim: Settings shows Signed in")
        XCTAssertNil(JWT.claim("email", in: "not-a-jwt"))
    }

    func testCallbackParsing() throws {
        let oauth = PodGlueOAuth(config: testConfig)
        XCTAssertEqual(try oauth.code(fromCallback: URL(string: "stageview://oauth/callback?code=abc&state=s1")!, expectedState: "s1"), "abc")
        XCTAssertThrowsError(try oauth.code(fromCallback: URL(string: "stageview://oauth/callback?code=abc&state=other")!, expectedState: "s1")) {
            XCTAssertEqual($0 as? PodGlueOAuth.Failure, .stateMismatch)
        }
        XCTAssertThrowsError(try oauth.code(fromCallback: URL(string: "stageview://oauth/callback?error=access_denied&state=s1")!, expectedState: "s1")) {
            XCTAssertEqual($0 as? PodGlueOAuth.Failure, .cancelled)
        }
        XCTAssertThrowsError(try oauth.code(fromCallback: URL(string: "https://evil.test/?code=abc&state=s1")!, expectedState: "s1"))
    }

    // MARK: Token exchange and refresh

    func testCodeExchangePostsFormAndReadsTokens() async throws {
        let access = fakeJWT(["sub": "u1", "email": "host@example.com", "client_id": "stageview-test"])
        MockHTTP.reset { _ in .json(["access_token": access, "refresh_token": "r1", "expires_in": 3600, "token_type": "bearer"]) }
        let oauth = PodGlueOAuth(config: testConfig, session: MockHTTP.session)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let tokens = try await oauth.exchange(code: "the-code", verifier: "the-verifier", now: now)

        XCTAssertEqual(tokens.accessToken, access)
        XCTAssertEqual(tokens.refreshToken, "r1")
        XCTAssertEqual(tokens.expiresAt, now.addingTimeInterval(3600))
        XCTAssertEqual(tokens.email, "host@example.com")

        let request = try XCTUnwrap(MockHTTP.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://api.example.test/auth/v1/oauth/token")
        XCTAssertEqual(request.headers["Content-Type"], "application/x-www-form-urlencoded")
        XCTAssertNil(request.headers["Authorization"], "public client: no secret, no basic auth")
        XCTAssertEqual(request.form, [
            "grant_type": "authorization_code", "code": "the-code", "code_verifier": "the-verifier",
            "client_id": "stageview-test", "redirect_uri": "stageview://oauth/callback",
        ])
    }

    func testRefreshSendsRefreshTokenAndKeepsItWhenNotRotated() async throws {
        MockHTTP.reset { _ in .json(["access_token": "a2", "expires_in": 60]) }
        let oauth = PodGlueOAuth(config: testConfig, session: MockHTTP.session)
        let old = PodGlueTokens(accessToken: "a1", refreshToken: "r1", expiresAt: .distantPast, email: "host@example.com")
        let fresh = try await oauth.refresh(old)
        XCTAssertEqual(fresh.accessToken, "a2")
        XCTAssertEqual(fresh.refreshToken, "r1")
        XCTAssertEqual(fresh.email, "host@example.com")
        XCTAssertEqual(MockHTTP.requests.first?.form, ["grant_type": "refresh_token", "refresh_token": "r1", "client_id": "stageview-test"])
    }

    func testRefreshRefusedMeansSignedOut() async {
        MockHTTP.reset { _ in .json(["error": "invalid_grant", "error_description": "Refresh token revoked"], status: 400) }
        let oauth = PodGlueOAuth(config: testConfig, session: MockHTTP.session)
        do {
            _ = try await oauth.refresh(PodGlueTokens(accessToken: "a1", refreshToken: "r1", expiresAt: .distantPast))
            XCTFail("expected expired")
        } catch {
            XCTAssertEqual(error as? PodGlueOAuth.Failure, .expired)
        }
    }

    func testCodeExchangeErrorIsReadable() async {
        MockHTTP.reset { _ in .json(["error": "invalid_request", "error_description": "Bad code verifier"], status: 400) }
        let oauth = PodGlueOAuth(config: testConfig, session: MockHTTP.session)
        do {
            _ = try await oauth.exchange(code: "c", verifier: "v")
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? PodGlueOAuth.Failure, .refused(status: 400, message: "Bad code verifier"))
        }
    }

    // MARK: Token manager

    func testManagerRefreshesExpiringTokenOnceForConcurrentCallers() async throws {
        MockHTTP.reset { _ in .json(["access_token": "fresh", "refresh_token": "r2", "expires_in": 3600]) }
        MockHTTP.delay = 0.1
        let store = MemoryTokenStore(PodGlueTokens(accessToken: "stale", refreshToken: "r1", expiresAt: Date().addingTimeInterval(10)))
        let manager = PodGlueTokenManager(store: store, oauth: PodGlueOAuth(config: testConfig, session: MockHTTP.session))
        async let a = manager.accessToken(forceRefresh: false)
        async let b = manager.accessToken(forceRefresh: false)
        let tokens = try await [a, b]
        XCTAssertEqual(tokens, ["fresh", "fresh"])
        XCTAssertEqual(MockHTTP.requests.count, 1)
        XCTAssertEqual(store.tokens?.refreshToken, "r2")
    }

    func testManagerUsesValidTokenWithoutNetwork() async throws {
        MockHTTP.reset { _ in XCTFail("no request expected"); return .json([:]) }
        let store = MemoryTokenStore(PodGlueTokens(accessToken: "good", refreshToken: "r1", expiresAt: Date().addingTimeInterval(3600)))
        let manager = PodGlueTokenManager(store: store, oauth: PodGlueOAuth(config: testConfig, session: MockHTTP.session))
        let token = try await manager.accessToken(forceRefresh: false)
        XCTAssertEqual(token, "good")
        XCTAssertTrue(MockHTTP.requests.isEmpty)
    }

    func testManagerClearsTokensWhenRefreshIsRefused() async {
        MockHTTP.reset { _ in .json(["error": "invalid_grant"], status: 400) }
        let store = MemoryTokenStore(PodGlueTokens(accessToken: "old", refreshToken: "r1", expiresAt: Date().addingTimeInterval(3600)))
        let manager = PodGlueTokenManager(store: store, oauth: PodGlueOAuth(config: testConfig, session: MockHTTP.session))
        let ended = expectation(description: "sign-in ended")
        await manager.setOnEnded { ended.fulfill() }
        do {
            _ = try await manager.accessToken(forceRefresh: true)
            XCTFail("expected failure")
        } catch {}
        await fulfillment(of: [ended], timeout: 1)
        XCTAssertNil(store.tokens)
    }

    func testManagerSignInEndedClearsTokensAndReports() async {
        let store = MemoryTokenStore(PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: .distantFuture))
        let manager = PodGlueTokenManager(store: store, oauth: PodGlueOAuth(config: testConfig))
        let ended = expectation(description: "sign-in ended")
        await manager.setOnEnded { ended.fulfill() }
        await manager.signInEnded()
        await fulfillment(of: [ended], timeout: 1)
        XCTAssertNil(store.tokens)
        do {
            _ = try await manager.accessToken(forceRefresh: false)
            XCTFail("expected not signed in")
        } catch {
            XCTAssertEqual(error as? PodGlueError, .notSignedIn)
        }
    }

    func testKeychainStoreRoundTrip() throws {
        // A throwaway account in the same service, removed afterwards.
        let store = KeychainTokenStore(account: "test-\(UUID().uuidString)")
        defer { store.clear() }
        let tokens = PodGlueTokens(accessToken: "a", refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 1_800_000_000), email: "x@y.z")
        store.save(tokens)
        guard let loaded = store.load() else {
            throw XCTSkip("Keychain not available to this test process")
        }
        XCTAssertEqual(loaded, tokens)
        store.save(PodGlueTokens(accessToken: "b", refreshToken: "r", expiresAt: tokens.expiresAt))
        XCTAssertEqual(store.load()?.accessToken, "b")
        store.clear()
        XCTAssertNil(store.load())
    }

    func testUnconfiguredStudioStaysOffAndTouchesNothing() {
        final class TrapStore: PodGlueTokenStore {
            var touched = false
            func load() -> PodGlueTokens? { touched = true; return nil }
            func save(_ tokens: PodGlueTokens) { touched = true }
            func clear() { touched = true }
        }
        MockHTTP.reset { _ in XCTFail("no request expected"); return .json([:]) }
        let trap = TrapStore()
        let studio = PodGlueStudio(config: PodGlueConfig(clientID: ""), tokenStore: trap, session: MockHTTP.session,
                                   uploadStore: PodGlueUploadStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        studio.start()
        studio.signIn()
        studio.loadShows()
        studio.recordingStarted()
        studio.recordingFinished(file: URL(fileURLWithPath: "/tmp/x.mov"), duration: 3)
        XCTAssertEqual(studio.account, .unavailable)
        XCTAssertFalse(studio.isSignedIn)
        XCTAssertFalse(studio.usingPodGlue)
        XCTAssertNil(studio.recording(for: URL(fileURLWithPath: "/tmp/x.mov")))
        XCTAssertFalse(trap.touched, "no Keychain access without a client id")
        XCTAssertTrue(MockHTTP.requests.isEmpty)
    }

    func testSignedOutStudioMakesNoCalls() {
        MockHTTP.reset { _ in XCTFail("no request expected"); return .json([:]) }
        let studio = PodGlueStudio(config: testConfig, tokenStore: MemoryTokenStore(), session: MockHTTP.session,
                                   uploadStore: PodGlueUploadStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        studio.source = .podglue
        studio.start()
        studio.loadShows()
        studio.loadEpisodes()
        studio.send(URL(fileURLWithPath: "/tmp/x.mov"))
        XCTAssertEqual(studio.account, .signedOut)
        XCTAssertFalse(studio.usingPodGlue)
        XCTAssertTrue(MockHTTP.requests.isEmpty)
        UserDefaults.standard.removeObject(forKey: "scriptSource")
    }
}
