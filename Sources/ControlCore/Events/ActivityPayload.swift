import Foundation

/// Payload for `event.kind = "activity_progressed"`: a generic mid-session
/// progress event (prompt submitted, tool running, notification, etc.).
///
/// Implements the `activity_progressed` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct ActivityPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var summary: String
    public var stage: SessionStage
    public var focus: FocusTarget?

    public init(
        sessionID: SessionIdentity,
        summary: String,
        stage: SessionStage,
        focus: FocusTarget? = nil
    ) {
        self.sessionID = sessionID
        self.summary = summary
        self.stage = stage
        self.focus = focus
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case summary
        case stage
        case focus
    }
}
