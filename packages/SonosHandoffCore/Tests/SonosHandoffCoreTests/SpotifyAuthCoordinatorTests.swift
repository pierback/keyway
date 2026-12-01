import Foundation
import Network
import Testing
@testable import SonosHandoffCore

@Suite(.serialized)
struct SpotifyAuthCoordinatorTests {
    @Test
    func loginWritesProjectTokenWhenKeychainSaveSucceeds() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.login()

        let tokenURL = applicationSupportDirectory.appendingPathComponent("project-webapi-token.json")
        let tokenData = try Data(contentsOf: tokenURL)
        let token = try #require(JSONSerialization.jsonObject(with: tokenData) as? [String: Any])
        #expect(token["access_token"] as? String == "access-token")
        #expect(token["refresh_token"] as? String == "refresh-token")
        #expect(token["client_id"] as? String == "client-id")
        #expect(token["expires_at"] as? Int != nil)
        #expect(token["user_id"] as? String == "listener")

        let callbackBody = await callbackCapture.waitForBody()
        #expect(callbackBody?.contains("Spotify sign-in completed.") == true)
        #expect(SuccessfulSpotifyTokenURLProtocol.recordedRequests().count == 2)
        let accountRequest = SuccessfulSpotifyTokenURLProtocol.recordedRequests().last
        #expect(accountRequest?.url?.absoluteString == "https://api.spotify.com/v1/me")
        #expect(accountRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer access-token")
    }

    @Test
    func loginRejectsTokenWithoutAccountProductBeforeSavingCredentials() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        SuccessfulSpotifyTokenURLProtocol.setAccountResponse(#"{"id":"listener","type":"user"}"#)
        let tokenStore = RecordingTokenStore()
        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: tokenStore,
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        let missingProductError = SpotifyAuthError.tokenExchangeFailed(
            "Spotify account product is unavailable. Sign in again to approve the required account scope."
        )
        await #expect(throws: missingProductError) {
            try await coordinator.login()
        }

        let tokenURL = applicationSupportDirectory.appendingPathComponent("project-webapi-token.json")
        #expect(!FileManager.default.fileExists(atPath: tokenURL.path))
        #expect(tokenStore.savedTokens().isEmpty)

        let callbackBody = await callbackCapture.waitForBody()
        #expect(callbackBody?.contains("Spotify account product is unavailable.") == true)
    }

    @Test
    func loginRetriesCallbackPortWhenDefaultPortFailsAfterStart() async throws {
        let occupiedListener = try await occupyDefaultCallbackPort()
        defer {
            occupiedListener.cancel()
        }

        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        let callbackCapture = CallbackCapture()
        let authorizationURLCapture = AuthorizationURLCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await authorizationURLCapture.record(authorizationURL)
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.login()

        let redirectPort = try #require(await authorizationURLCapture.redirectPort())
        #expect(redirectPort != Int(SpotifyAuthCoordinator.callbackPorts[0]))
        #expect(SpotifyAuthCoordinator.callbackPorts.map(Int.init).contains(redirectPort))

        let callbackBody = await callbackCapture.waitForBody()
        #expect(callbackBody?.contains("Spotify sign-in completed.") == true)
    }

    @Test
    func loginAbortsBeforeProjectTokenWhenKeychainSaveFails() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: FailingSaveTokenStore(),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        await #expect(throws: SpotifyAuthError.refreshTokenKeychainSaveFailed) {
            try await coordinator.login()
        }

        let tokenURL = applicationSupportDirectory.appendingPathComponent("project-webapi-token.json")
        #expect(!FileManager.default.fileExists(atPath: tokenURL.path))

        let callbackBody = await callbackCapture.waitForBody()
        #expect(callbackBody?.contains("Could not save Spotify credentials securely.") == true)
    }

    @Test
    func loginDesktopReusesSavedWebAPIUserIDWithoutCallingAccountEndpoint() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        try ProjectWebAPITokenStore(applicationSupportDirectory: applicationSupportDirectory).save(
            ProjectWebAPIToken(
                accessToken: "project-access-token",
                refreshToken: "project-refresh-token",
                clientID: "client-id",
                expiresAt: Int(Date().timeIntervalSince1970) + 3600,
                userID: "saved-user-id"
            )
        )
        SuccessfulSpotifyTokenURLProtocol.setAccountResponses([
            (body: "", statusCode: 429, headers: ["Retry-After": "18"]),
        ])

        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.loginDesktop()

        let desktopTokenURL = applicationSupportDirectory.appendingPathComponent("spotify-desktop-connect-tokens.json")
        let tokens = try JSONDecoder().decode([String: ConnectDesktopToken].self, from: Data(contentsOf: desktopTokenURL))
        let key = "SpotifyWebApiAuthCodePkce/\(SpotifyConnectTokenClient.desktopClientID)/saved-user-id"
        #expect(tokens[key]?.accessToken == "access-token")
        #expect(tokens[key]?.refreshToken == "refresh-token")
        #expect(SuccessfulSpotifyTokenURLProtocol.recordedRequests().map(\.url) == [SpotifyEndpoints.tokenURL])
    }

    @Test
    func loginDesktopUsesProjectWebAPITokenForAccountLookupWhenUserIDNotSaved() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        try ProjectWebAPITokenStore(applicationSupportDirectory: applicationSupportDirectory).save(
            ProjectWebAPIToken(
                accessToken: "project-access-token",
                refreshToken: "project-refresh-token",
                clientID: "client-id",
                expiresAt: Int(Date().timeIntervalSince1970) + 3600
            )
        )

        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.loginDesktop()

        let accountRequest = SuccessfulSpotifyTokenURLProtocol.recordedRequests()
            .first { $0.url?.absoluteString == "https://api.spotify.com/v1/me" }
        #expect(accountRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer project-access-token")

        let desktopTokenURL = applicationSupportDirectory.appendingPathComponent("spotify-desktop-connect-tokens.json")
        let tokens = try JSONDecoder().decode([String: ConnectDesktopToken].self, from: Data(contentsOf: desktopTokenURL))
        let key = "SpotifyWebApiAuthCodePkce/\(SpotifyConnectTokenClient.desktopClientID)/listener"
        #expect(tokens[key]?.accessToken == "access-token")
    }

    @Test
    func loginDesktopHonorsFullRetryAfterOnRateLimitedAccountCheck() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        SuccessfulSpotifyTokenURLProtocol.setAccountResponses([
            (body: "", statusCode: 429, headers: ["Retry-After": "18"]),
            (body: #"{"id":"listener","product":"premium","type":"user"}"#, statusCode: 200, headers: [:]),
        ])

        let sleepRecorder = SleepRecorder()
        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            sleep: { nanoseconds in
                await sleepRecorder.record(nanoseconds)
            },
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.loginDesktop()

        #expect(await sleepRecorder.recordedNanoseconds() == [18_000_000_000])
        let accountRequests = SuccessfulSpotifyTokenURLProtocol.recordedRequests()
            .filter { $0.url?.absoluteString == "https://api.spotify.com/v1/me" }
        #expect(accountRequests.count == 2)
    }

    @Test
    func loginAbortsImmediatelyWhenRetryAfterExceedsLimit() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        SuccessfulSpotifyTokenURLProtocol.setAccountResponses([
            (body: "", statusCode: 429, headers: ["Retry-After": "3600"]),
        ])

        let sleepRecorder = SleepRecorder()
        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: "client-id")),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            sleep: { nanoseconds in
                await sleepRecorder.record(nanoseconds)
            },
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        let expectedError = SpotifyAuthError.tokenExchangeFailed(
            "Spotify account check returned HTTP 429 (Retry-After: 3600)."
        )
        await #expect(throws: expectedError) {
            try await coordinator.login()
        }

        #expect(await sleepRecorder.recordedNanoseconds().isEmpty)
        let accountRequests = SuccessfulSpotifyTokenURLProtocol.recordedRequests()
            .filter { $0.url?.absoluteString == "https://api.spotify.com/v1/me" }
        #expect(accountRequests.count == 1)
    }

    @Test
    func loginUsesDefaultClientIDWhenConfigClientIDIsMissing() async throws {
        let applicationSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonos-handoff-auth-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: applicationSupportDirectory)
            SuccessfulSpotifyTokenURLProtocol.reset()
        }

        let callbackCapture = CallbackCapture()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [SuccessfulSpotifyTokenURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfiguration)

        let coordinator = SpotifyAuthCoordinator(
            tokenStore: MockTokenStore(token: nil),
            configStore: MockConfigStore(config: AppConfig(spotifyClientID: nil)),
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            browserOpener: { authorizationURL in
                Task {
                    await openSpotifyCallback(from: authorizationURL, callbackCapture: callbackCapture)
                }
                return true
            }
        )

        try await coordinator.login()

        let tokenURL = applicationSupportDirectory.appendingPathComponent("project-webapi-token.json")
        let tokenData = try Data(contentsOf: tokenURL)
        let token = try #require(JSONSerialization.jsonObject(with: tokenData) as? [String: Any])
        #expect(token["client_id"] as? String == SpotifyAuthCoordinator.defaultClientID)
    }
}

private final class SuccessfulSpotifyTokenURLProtocol: URLProtocol, @unchecked Sendable {
    private static let recorder = SpotifyAuthRequestRecorder()

    static func reset() {
        recorder.reset()
    }

    static func setAccountResponse(_ body: String, statusCode: Int = 200) {
        recorder.setAccountResponses([(body: body, statusCode: statusCode, headers: [:])])
    }

    static func setAccountResponses(_ responses: [(body: String, statusCode: Int, headers: [String: String])]) {
        recorder.setAccountResponses(responses)
    }

    static func recordedRequests() -> [URLRequest] {
        recorder.recordedRequests()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url == SpotifyEndpoints.tokenURL
            || request.url?.absoluteString == "https://api.spotify.com/v1/me"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.recorder.record(request)
        let isAccountRequest = request.url?.absoluteString == "https://api.spotify.com/v1/me"
        let accountReply = isAccountRequest ? Self.recorder.nextAccountResponse() : nil
        let body = Data((accountReply?.body ?? #"{"access_token":"access-token","refresh_token":"refresh-token"}"#).utf8)
        var headers = ["Content-Type": "application/json"]
        if let extraHeaders = accountReply?.headers {
            headers.merge(extraHeaders) { _, new in new }
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: accountReply?.statusCode ?? 200,
            httpVersion: nil,
            headerFields: headers
        )!

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SpotifyAuthRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var accountResponses: [(body: String, statusCode: Int, headers: [String: String])] = [
        (body: #"{"id":"listener","product":"premium","type":"user"}"#, statusCode: 200, headers: [:]),
    ]

    func reset() {
        lock.lock()
        requests = []
        accountResponses = [
            (body: #"{"id":"listener","product":"premium","type":"user"}"#, statusCode: 200, headers: [:]),
        ]
        lock.unlock()
    }

    func setAccountResponses(_ responses: [(body: String, statusCode: Int, headers: [String: String])]) {
        lock.lock()
        accountResponses = responses
        lock.unlock()
    }

    func record(_ request: URLRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    func recordedRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func nextAccountResponse() -> (body: String, statusCode: Int, headers: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        if accountResponses.count > 1 {
            return accountResponses.removeFirst()
        }
        return accountResponses[0]
    }
}

private actor SleepRecorder {
    private var sleeps: [UInt64] = []

    func record(_ nanoseconds: UInt64) {
        sleeps.append(nanoseconds)
    }

    func recordedNanoseconds() -> [UInt64] {
        sleeps
    }
}

private final class RecordingTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String] = []

    func saveRefreshToken(_ token: String) throws {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func loadRefreshToken() throws -> String? {
        nil
    }

    func deleteRefreshToken() throws {}

    func savedTokens() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return tokens
    }
}

private actor CallbackCapture {
    private var body: String?

    func setBody(_ body: String) {
        self.body = body
    }

    func waitForBody() async -> String? {
        for _ in 0 ..< 50 {
            if let body {
                return body
            }

            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        return body
    }
}

private actor AuthorizationURLCapture {
    private var port: Int?

    func record(_ authorizationURL: URL) {
        guard
            let components = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false),
            let redirectURI = components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
            let redirectURL = URL(string: redirectURI)
        else {
            return
        }

        port = redirectURL.port
    }

    func redirectPort() -> Int? {
        port
    }
}

private func openSpotifyCallback(from authorizationURL: URL, callbackCapture: CallbackCapture) async {
    guard
        let components = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false),
        let redirectURI = components.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
        let state = components.queryItems?.first(where: { $0.name == "state" })?.value,
        let callbackURL = URL(string: "\(redirectURI)?code=authorization-code&state=\(state)")
    else {
        return
    }

    do {
        let (data, _) = try await URLSession.shared.data(from: callbackURL)
        await callbackCapture.setBody(String(data: data, encoding: .utf8) ?? "")
    } catch {
        await callbackCapture.setBody(error.localizedDescription)
    }
}

private func occupyDefaultCallbackPort() async throws -> NWListener {
    let defaultPort = NWEndpoint.Port(rawValue: SpotifyAuthCoordinator.callbackPorts[0])!
    let listener = try NWListener(using: .tcp, on: defaultPort)
    let queue = DispatchQueue(label: "keyway.spotify-auth-test-occupied-port")
    listener.newConnectionHandler = { connection in
        connection.cancel()
    }
    try await withCheckedThrowingContinuation { continuation in
        let gate = ListenerStartupGate(continuation: continuation)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                gate.resume(with: .success(()))
            case .failed(let error):
                gate.resume(with: .failure(error))
            default:
                break
            }
        }
        listener.start(queue: queue)
    }
    return listener
}

private final class ListenerStartupGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Void, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()

        guard let continuation else {
            return
        }

        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
