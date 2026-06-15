import Foundation

/// A three-part composite session identifier of the form
/// `<host>:<agent>:<agent_local_id>`. Host-scoped so two Macs with
/// colliding agent-local UUIDs do not clash through the relay.
///
/// Implements the session-identity composite specified in
/// docs/design/protocol.md §5.6.
public struct SessionIdentity: Hashable, Codable, Sendable {
    public let host: String
    public let agent: AgentKind
    public let agentLocalID: String

    public init(host: String, agent: AgentKind, agentLocalID: String) {
        self.host = host
        self.agent = agent
        self.agentLocalID = agentLocalID
    }

    /// Canonical `host:agent:agent_local_id` string form used on the wire.
    public var stringValue: String {
        "\(host):\(agent.rawValue):\(agentLocalID)"
    }

    /// Parses a canonical `host:agent:agent_local_id` string. The
    /// `agent_local_id` segment may itself contain `:` characters
    /// (legal — only the first two `:` are separators).
    public init?(_ string: String) {
        let parts = string.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let host = String(parts[0])
        let agentRaw = String(parts[1])
        let local = String(parts[2])
        guard !host.isEmpty, !local.isEmpty, let agent = AgentKind(rawValue: agentRaw) else {
            return nil
        }
        self.host = host
        self.agent = agent
        self.agentLocalID = local
    }

    // MARK: Codable — wire form is the single composite string.

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = SessionIdentity(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid SessionIdentity composite: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stringValue)
    }
}
