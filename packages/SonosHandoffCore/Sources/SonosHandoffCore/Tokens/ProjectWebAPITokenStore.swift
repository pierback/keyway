import Foundation

public struct ProjectWebAPIToken: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var clientID: String
    public var expiresAt: Int?
    public var userID: String?

    public init(
        accessToken: String,
        refreshToken: String,
        clientID: String,
        expiresAt: Int? = nil,
        userID: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.clientID = clientID
        self.expiresAt = expiresAt
        self.userID = userID
    }

    public var isComplete: Bool {
        hasCredentials && expiresAt != nil
    }

    public var hasCredentials: Bool {
        !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case clientID = "client_id"
        case expiresAt = "expires_at"
        case userID = "user_id"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        refreshToken = try container.decode(String.self, forKey: .refreshToken)
        clientID = try container.decode(String.self, forKey: .clientID)
        expiresAt = try container.decodeIfPresent(Int.self, forKey: .expiresAt)
        userID = try container.decodeIfPresent(String.self, forKey: .userID)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accessToken, forKey: .accessToken)
        try container.encode(refreshToken, forKey: .refreshToken)
        try container.encode(clientID, forKey: .clientID)
        try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try container.encodeIfPresent(userID, forKey: .userID)
    }
}

public enum SensitiveFileError: Error, Equatable, Sendable {
    case fileTooLarge
}

public struct ProjectWebAPITokenStore: Sendable {
    let tokenURL: URL

    public init(applicationSupportDirectory: URL = ConfigPaths.applicationSupportDirectory) {
        self.tokenURL = applicationSupportDirectory.appendingPathComponent("project-webapi-token.json")
    }

    public static let maxTokenFileSize = 1_048_576

    public static func sensitiveFileData(at url: URL, maxSize: Int = maxTokenFileSize) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let fileSize = attributes[.size] as? Int, fileSize > maxSize {
            throw SensitiveFileError.fileTooLarge
        }

        return try Data(contentsOf: url)
    }

    public static func writeSensitiveFileData(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    public func load() throws -> ProjectWebAPIToken? {
        guard FileManager.default.fileExists(atPath: tokenURL.path) else {
            return nil
        }

        let data: Data
        do {
            data = try Self.sensitiveFileData(at: tokenURL)
        } catch SensitiveFileError.fileTooLarge {
            return nil
        } catch {
            throw error
        }

        return try JSONDecoder().decode(ProjectWebAPIToken.self, from: data)
    }

    public func save(_ token: ProjectWebAPIToken) throws {
        let data = try JSONEncoder.projectWebAPITokenFile.encode(token)
        try Self.writeSensitiveFileData(data, to: tokenURL)
    }

    public func delete() throws {
        guard FileManager.default.fileExists(atPath: tokenURL.path) else {
            return
        }

        try FileManager.default.removeItem(at: tokenURL)
    }

    public func hasCompleteToken() -> Bool {
        guard let token = try? load() else {
            return false
        }

        return token.isComplete
    }
}

private extension JSONEncoder {
    static var projectWebAPITokenFile: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
