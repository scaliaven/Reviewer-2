import Foundation

/// Greeting payload sent by a Control Tower socket immediately after a
/// client connects, before any other envelopes.
///
/// Implements the greeting payload shape shown in
/// docs/design/protocol.md §5.2 (example: "Greeting").
public struct HookGreeting: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var server: String
    public var capabilities: [String]

    public init(schemaVersion: Int, server: String, capabilities: [String]) {
        self.schemaVersion = schemaVersion
        self.server = server
        self.capabilities = capabilities
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case server
        case capabilities
    }
}
