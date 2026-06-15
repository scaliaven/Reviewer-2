import Foundation

/// Payload for `event.kind = "focus_updated"`: the terminal / IDE focus
/// hint changed for a session.
///
/// Implements the `focus_updated` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct FocusUpdatedPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var focus: FocusTarget

    public init(sessionID: SessionIdentity, focus: FocusTarget) {
        self.sessionID = sessionID
        self.focus = focus
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case focus
    }
}
