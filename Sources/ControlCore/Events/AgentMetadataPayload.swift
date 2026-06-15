import Foundation

/// Payload for `event.kind = "agent_metadata_merged"`: per-agent typed
/// metadata refresh, with an opaque `agent_payload` blob whose shape is
/// owned by the per-agent adapter on the receiving side.
///
/// Implements the `agent_metadata_merged` row of the event vocabulary in
/// docs/design/protocol.md §5.3, folding the five prior-art
/// `*SessionMetadataUpdated` variants into a single discriminated event.
public struct AgentMetadataPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var agent: AgentKind
    /// Opaque, per-agent JSON value. The reducer treats it as a black
    /// box; only the matching agent adapter decodes it. See
    /// docs/design/protocol.md §5.3 (`agent_metadata_merged` row).
    public var agentPayload: JSONValue

    public init(sessionID: SessionIdentity, agent: AgentKind, agentPayload: JSONValue) {
        self.sessionID = sessionID
        self.agent = agent
        self.agentPayload = agentPayload
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case agent
        case agentPayload = "agent_payload"
    }
}
