import Foundation

/// A `reply` envelope's payload — the app's directive back to a blocked
/// hook CLI (e.g., the user's approval decision). v1 only uses
/// `kind == "directive"`.
///
/// Implements the reply payload shape shown in
/// docs/design/protocol.md §5.2 (example: "Reply — directive back to the
/// hook CLI").
public struct HookReply: Codable, Sendable, Equatable {
    public var kind: String
    public var agent: AgentKind
    /// Opaque per-agent JSON value; serialised verbatim to the hook's
    /// stdout in the agent's expected JSON shape. See
    /// docs/design/protocol.md §5.2.1 ("Reply — directive back to the
    /// hook CLI").
    public var agentPayload: JSONValue

    public init(kind: String = "directive", agent: AgentKind, agentPayload: JSONValue) {
        self.kind = kind
        self.agent = agent
        self.agentPayload = agentPayload
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case agent
        case agentPayload = "agent_payload"
    }
}
