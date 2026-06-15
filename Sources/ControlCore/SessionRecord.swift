import Foundation

/// The per-session value-type record stored inside the `SessionLedger`.
/// All UI bindings on Mac and iPhone are pure projections of this struct.
///
/// Implements the `SessionRecord` value named in
/// docs/design/protocol.md §5.1 (clean-room rename of the prior art's
/// `AgentSession`).
public struct SessionRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: SessionIdentity
    public var stage: SessionStage
    public var title: String
    public var summary: String
    public var firstSeenAt: Date
    public var updatedAt: Date
    public var focus: FocusTarget?
    public var pendingApproval: ApprovalPrompt?
    public var pendingApprovalID: String?
    public var pendingChoice: ChoicePrompt?
    public var pendingChoiceID: String?
    public var interrupted: Bool
    /// Opaque, per-agent metadata value. Owned by the agent adapter on
    /// the receiving side; the reducer copies it through verbatim. See
    /// docs/design/protocol.md §5.3 (`agent_metadata_merged`).
    public var agentMetadata: JSONValue?

    public init(
        id: SessionIdentity,
        stage: SessionStage,
        title: String,
        summary: String,
        firstSeenAt: Date,
        updatedAt: Date,
        focus: FocusTarget? = nil,
        pendingApproval: ApprovalPrompt? = nil,
        pendingApprovalID: String? = nil,
        pendingChoice: ChoicePrompt? = nil,
        pendingChoiceID: String? = nil,
        interrupted: Bool = false,
        agentMetadata: JSONValue? = nil
    ) {
        self.id = id
        self.stage = stage
        self.title = title
        self.summary = summary
        self.firstSeenAt = firstSeenAt
        self.updatedAt = updatedAt
        self.focus = focus
        self.pendingApproval = pendingApproval
        self.pendingApprovalID = pendingApprovalID
        self.pendingChoice = pendingChoice
        self.pendingChoiceID = pendingChoiceID
        self.interrupted = interrupted
        self.agentMetadata = agentMetadata
    }
}
