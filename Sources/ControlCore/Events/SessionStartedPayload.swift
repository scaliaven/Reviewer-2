import Foundation

/// Payload for `event.kind = "session_started"`: the first hook the app
/// sees for a previously unknown session.
///
/// Implements the `session_started` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct SessionStartedPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var agent: AgentKind
    public var title: String
    public var summary: String
    public var initialStage: SessionStage
    public var focus: FocusTarget?
    /// Opaque, per-agent JSON value. The wire layer does not inspect it;
    /// only the per-agent adapter on either side decodes it. See
    /// docs/design/protocol.md §5.2.1 (the `agent_payload` object in the
    /// "Event — session started" example).
    public var agentPayload: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case agent
        case title
        case summary
        case initialStage = "initial_stage"
        case focus
        case agentPayload = "agent_payload"
    }

    public init(
        sessionID: SessionIdentity,
        agent: AgentKind,
        title: String,
        summary: String,
        initialStage: SessionStage,
        focus: FocusTarget? = nil,
        agentPayload: JSONValue? = nil
    ) {
        self.sessionID = sessionID
        self.agent = agent
        self.title = title
        self.summary = summary
        self.initialStage = initialStage
        self.focus = focus
        self.agentPayload = agentPayload
    }
}
