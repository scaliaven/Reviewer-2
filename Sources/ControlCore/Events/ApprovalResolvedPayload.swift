import Foundation

/// Payload for `event.kind = "approval_resolved"`: the user answered an
/// approval prompt — either in the app or "out of band" (e.g., they
/// answered in the terminal).
///
/// Implements the `approval_resolved` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct ApprovalResolvedPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var approvalID: String
    public var outcome: ApprovalOutcome
    public var summary: String?

    public init(
        sessionID: SessionIdentity,
        approvalID: String,
        outcome: ApprovalOutcome,
        summary: String? = nil
    ) {
        self.sessionID = sessionID
        self.approvalID = approvalID
        self.outcome = outcome
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case approvalID = "approval_id"
        case outcome
        case summary
    }
}
