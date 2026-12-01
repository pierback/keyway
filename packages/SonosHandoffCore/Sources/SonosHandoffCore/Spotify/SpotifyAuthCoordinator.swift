import Foundation

public protocol SpotifyAuthCoordinating: Sendable {
    func login() async throws
    func loginDesktop() async throws
}

public enum SpotifyAuthError: LocalizedError, Equatable {
    case missingClientID
    case couldNotOpenBrowser
    case callbackListenerFailed
    case callbackTimedOut
    case missingAuthorizationCode
    case invalidCallbackState
    case tokenExchangeFailed(String)
    case refreshTokenKeychainSaveFailed

    public var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "Spotify Client ID is required before signing in."
        case .couldNotOpenBrowser:
            return "Could not open the browser for Spotify sign-in."
        case .callbackListenerFailed:
            return "Could not start the local Spotify callback listener."
        case .callbackTimedOut:
            return "Spotify sign-in timed out before the browser callback completed."
        case .missingAuthorizationCode:
            return "Spotify did not return an authorization code."
        case .invalidCallbackState:
            return "Spotify sign-in returned an invalid state token."
        case .tokenExchangeFailed(let details):
            return "Spotify token exchange failed: \(details)"
        case .refreshTokenKeychainSaveFailed:
            return "Could not save Spotify credentials securely. Check Keychain access and try again."
        }
    }
}

public final class SpotifyAuthCoordinator: SpotifyAuthCoordinating, @unchecked Sendable {
    public static let defaultClientID = "f8bd8fc9a72a458eb359333b4f3cda14"
    public static let callbackHost = SpotifyAuthCallbackServer.host
    public static let callbackPorts = SpotifyAuthCallbackServer.ports
    public static let callbackPath = SpotifyAuthCallbackServer.path
    private static let desktopCallbackPorts: [UInt16] = [8898]
    private static let desktopCallbackPath = "/login"
    private static let desktopScopes = ["streaming", SpotifyScopes.userReadPrivate]

    private let tokenStore: TokenStoring
    private let configStore: ConfigStoring
    private let logger: Logger
    private let urlSession: URLSession
    private let browserOpener: @Sendable (URL) -> Bool
    private let projectTokenStore: ProjectWebAPITokenStore
    private let projectAccessTokenProvider: SpotifyProjectAccessTokenProvider
    private let desktopTokenURL: URL
    private let sleep: @Sendable (UInt64) async throws -> Void

    public convenience init(
        tokenStore: TokenStoring,
        configStore: ConfigStoring,
        logger: Logger = Logger(),
        urlSession: URLSession = .shared,
        applicationSupportDirectory: URL = ConfigPaths.applicationSupportDirectory,
        browserOpener: @escaping @Sendable (URL) -> Bool
    ) {
        self.init(
            tokenStore: tokenStore,
            configStore: configStore,
            logger: logger,
            urlSession: urlSession,
            applicationSupportDirectory: applicationSupportDirectory,
            sleep: { try await Task.sleep(nanoseconds: $0) },
            browserOpener: browserOpener
        )
    }

    init(
        tokenStore: TokenStoring,
        configStore: ConfigStoring,
        logger: Logger = Logger(),
        urlSession: URLSession = .shared,
        applicationSupportDirectory: URL = ConfigPaths.applicationSupportDirectory,
        sleep: @escaping @Sendable (UInt64) async throws -> Void,
        browserOpener: @escaping @Sendable (URL) -> Bool
    ) {
        self.tokenStore = tokenStore
        self.configStore = configStore
        self.logger = logger
        self.urlSession = urlSession
        self.projectTokenStore = ProjectWebAPITokenStore(applicationSupportDirectory: applicationSupportDirectory)
        self.projectAccessTokenProvider = SpotifyProjectAccessTokenProvider(
            applicationSupportDirectory: applicationSupportDirectory,
            tokenClient: SpotifyConnectTokenClient(urlSession: urlSession)
        )
        self.desktopTokenURL = applicationSupportDirectory.appendingPathComponent("spotify-desktop-connect-tokens.json")
        self.sleep = sleep
        self.browserOpener = browserOpener
    }

    public func login() async throws {
        let config = try configStore.load()
        let configuredClientID = config.spotifyClientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID = configuredClientID?.isEmpty == false ? configuredClientID! : Self.defaultClientID

        let authorizationRequest = SpotifyAuthorizationRequest(clientID: clientID)

        let browserOpener = browserOpener
        try await SpotifyAuthCallbackServer.completeAuthorization(expectedState: authorizationRequest.state, completion: { authorizationCode, redirectURI in
            let tokenResponse = try await self.exchangeCode(
                authorizationCode,
                clientID: clientID,
                redirectURI: redirectURI.absoluteString,
                codeVerifier: authorizationRequest.codeVerifier
            )

            let profile = try await self.accountProfile(accessToken: tokenResponse.accessToken)
            guard profile.product?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                throw SpotifyAuthError.tokenExchangeFailed("Spotify account product is unavailable. Sign in again to approve the required account scope.")
            }

            do {
                try self.tokenStore.saveRefreshToken(tokenResponse.refreshToken)
            } catch {
                self.logger.log(.error, "Keychain refresh token save failed. Spotify sign-in aborted before writing token file.")
                throw SpotifyAuthError.refreshTokenKeychainSaveFailed
            }
            try self.projectTokenStore.save(ProjectWebAPIToken(
                accessToken: tokenResponse.accessToken,
                refreshToken: tokenResponse.refreshToken,
                clientID: clientID,
                expiresAt: tokenResponse.expiresAt,
                userID: profile.id
            ))
        }, openAuthorizationURL: { redirectURI in
            let authorizationURL = SpotifyAuthorizationRequest.authorizationURL(
                clientID: clientID,
                redirectURI: redirectURI.absoluteString,
                state: authorizationRequest.state,
                codeVerifier: authorizationRequest.codeVerifier
            )

            return browserOpener(authorizationURL)
        })
        logger.log(.info, "Spotify authentication completed.")
    }

    /// Signs in through the Spotify desktop client so Keyway can mint the Connect tokens Sonos handoff needs.
    public func loginDesktop() async throws {
        let clientID = SpotifyConnectTokenClient.desktopClientID
        let authorizationRequest = SpotifyAuthorizationRequest(clientID: clientID)
        let desktopTokenURL = desktopTokenURL
        let browserOpener = browserOpener
        try await SpotifyAuthCallbackServer.completeAuthorization(
            expectedState: authorizationRequest.state,
            ports: Self.desktopCallbackPorts,
            path: Self.desktopCallbackPath,
            completion: { authorizationCode, redirectURI in
                let tokenResponse = try await self.exchangeCode(
                    authorizationCode,
                    clientID: clientID,
                    redirectURI: redirectURI.absoluteString,
                    codeVerifier: authorizationRequest.codeVerifier
                )
                let userID: String
                if let projectToken = try self.projectTokenStore.load() {
                    if let savedUserID = projectToken.userID?.trimmingCharacters(in: .whitespacesAndNewlines), !savedUserID.isEmpty {
                        userID = savedUserID
                    } else if projectToken.hasCredentials {
                        let projectAccessToken = try await self.projectAccessTokenProvider.accessToken()
                        userID = try await self.accountProfile(accessToken: projectAccessToken).id
                    } else {
                        userID = try await self.accountProfile(accessToken: tokenResponse.accessToken).id
                    }
                } else {
                    userID = try await self.accountProfile(accessToken: tokenResponse.accessToken).id
                }
                let tokens = [
                    "SpotifyWebApiAuthCodePkce/\(clientID)/\(userID)": ConnectDesktopToken(
                        accessToken: tokenResponse.accessToken,
                        refreshToken: tokenResponse.refreshToken,
                        expiresAt: tokenResponse.expiresAt
                    ),
                ]
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try ProjectWebAPITokenStore.writeSensitiveFileData(encoder.encode(tokens), to: desktopTokenURL)
            },
            openAuthorizationURL: { redirectURI in
                browserOpener(SpotifyAuthorizationRequest.authorizationURL(
                    clientID: clientID,
                    redirectURI: redirectURI.absoluteString,
                    state: authorizationRequest.state,
                    codeVerifier: authorizationRequest.codeVerifier,
                    scopes: Self.desktopScopes
                ))
            }
        )
        logger.log(.info, "Spotify desktop authentication completed.")
    }

    private func exchangeCode(
        _ code: String,
        clientID: String,
        redirectURI: String,
        codeVerifier: String
    ) async throws -> TokenExchangeResponse {
        var request = URLRequest(url: SpotifyEndpoints.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncodedBody([
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": codeVerifier,
        ])

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SpotifyAuthError.tokenExchangeFailed("Unexpected response.")
        }

        guard 200 ..< 300 ~= httpResponse.statusCode else {
            throw SpotifyAuthError.tokenExchangeFailed("HTTP \(httpResponse.statusCode)")
        }

        let decoder = JSONDecoder()
        let payload = try decoder.decode(TokenExchangePayload.self, from: data)
        guard let refreshToken = payload.refreshToken, !refreshToken.isEmpty else {
            throw SpotifyAuthError.tokenExchangeFailed("Spotify did not return a refresh token.")
        }

        guard let accessToken = payload.accessToken, !accessToken.isEmpty else {
            throw SpotifyAuthError.tokenExchangeFailed("Spotify did not return an access token.")
        }

        let expiresIn = max(payload.expiresIn ?? 3600, 60)
        return TokenExchangeResponse(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Int(Date().timeIntervalSince1970) + expiresIn
        )
    }

    private func accountProfile(accessToken: String) async throws -> SpotifyAccountProfile {
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        for attempt in 0 ... Self.maxRateLimitRetries {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw SpotifyAuthError.tokenExchangeFailed("Unexpected account response.")
            }
            if httpResponse.statusCode == 429, attempt < Self.maxRateLimitRetries {
                let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap(Double.init) ?? 1
                if retryAfter >= 0, retryAfter <= Self.maxRateLimitRetryAfterSeconds {
                    logger.log(.info, "Spotify account check rate limited; retrying after \(retryAfter)s.")
                    try await sleep(UInt64(retryAfter * 1_000_000_000))
                    continue
                }
            }
            guard 200 ..< 300 ~= httpResponse.statusCode else {
                let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After") ?? "none"
                throw SpotifyAuthError.tokenExchangeFailed("Spotify account check returned HTTP \(httpResponse.statusCode) (Retry-After: \(retryAfter)).")
            }

            return try JSONDecoder().decode(SpotifyAccountProfile.self, from: data)
        }
        preconditionFailure("Retry loop exits through return or throw.")
    }

    private static let maxRateLimitRetries = 2
    private static let maxRateLimitRetryAfterSeconds: Double = 60

    private static func formEncodedBody(_ parameters: [String: String]) -> Data {
        let value = parameters.map { key, value in
            "\(urlEncode(key))=\(urlEncode(value))"
        }
        .sorted()
        .joined(separator: "&")

        return Data(value.utf8)
    }

    private static func urlEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&="))) ?? value
    }
}

private struct SpotifyAccountProfile: Decodable {
    let id: String
    let product: String?
}

private struct TokenExchangePayload: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: Int?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }
}

private struct TokenExchangeResponse {
    let accessToken: String
    let refreshToken: String
    let expiresAt: Int
}
