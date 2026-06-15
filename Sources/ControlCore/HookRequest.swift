import Foundation

/// A `request` envelope's payload — the hook CLI submitting one
/// per-invocation hook delivery. v1 only uses `kind == "deliver_hook"`.
///
/// Implements the request payload shape shown in
/// docs/design/protocol.md §5.2 (example: "Request — hook submitting a
/// payload").
public struct HookRequest: Codable, Sendable, Equatable {
    public var kind: String
    public var agent: AgentKind
    public var agentEvent: String
    public var sessionID: SessionIdentity
    public var expectsReply: Bool
    public var deadlineMs: Int
    /// Opaque per-agent JSON value, decoded only by the matching
    /// adapter. See docs/design/protocol.md §5.2.1 ("Request — hook
    /// submitting a payload").
    public var agentPayload: JSONValue

    public init(
        kind: String = "deliver_hook",
        agent: AgentKind,
        agentEvent: String,
        sessionID: SessionIdentity,
        expectsReply: Bool,
        deadlineMs: Int,
        agentPayload: JSONValue
    ) {
        self.kind = kind
        self.agent = agent
        self.agentEvent = agentEvent
        self.sessionID = sessionID
        self.expectsReply = expectsReply
        self.deadlineMs = deadlineMs
        self.agentPayload = agentPayload
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case agent
        case agentEvent = "agent_event"
        case sessionID = "session_id"
        case expectsReply = "expects_reply"
        case deadlineMs = "deadline_ms"
        case agentPayload = "agent_payload"
    }
}
