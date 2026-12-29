import Foundation

/// Tokens for the signed-in account. Printing it never reveals them.
public struct BlinkSession: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var accountID: Int
    var region: String

    public var description: String { "BlinkSession(redacted)" }
    public var debugDescription: String { description }
}

/// What is kept between launches. The password is never part of it.
public struct StoredCredentials: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Generated once per install. Blink ties the 2FA approval to it.
    var hardwareID: String
    var session: BlinkSession?

    static func new() -> StoredCredentials {
        StoredCredentials(hardwareID: UUID().uuidString, session: nil)
    }

    public var description: String { "StoredCredentials(redacted)" }
    public var debugDescription: String { description }
}

public protocol CredentialStore: Sendable {
    func load() throws -> StoredCredentials?
    func save(_ credentials: StoredCredentials) throws
}
