import Foundation

/// Payload for `event.kind = "approval_requested"`: the agent wants a
/// user-visible approve/deny decision before continuing.
///
/// Implements the `approval_requested` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct ApprovalRequestPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var approvalID: String
    public var prompt: ApprovalPrompt

    public init(sessionID: SessionIdentity, approvalID: String, prompt: ApprovalPrompt) {
        self.sessionID = sessionID
        self.approvalID = approvalID
        self.prompt = prompt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case approvalID = "approval_id"
        case prompt
    }
}
