import Foundation

/// Payload for `event.kind = "choice_resolved"`: the user answered a
/// choice prompt (in app or elsewhere).
///
/// Implements the `choice_resolved` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct ChoiceResolvedPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var choiceID: String
    public var selection: ChoiceSelection
    public var summary: String?

    public init(
        sessionID: SessionIdentity,
        choiceID: String,
        selection: ChoiceSelection,
        summary: String? = nil
    ) {
        self.sessionID = sessionID
        self.choiceID = choiceID
        self.selection = selection
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case choiceID = "choice_id"
        case selection
        case summary
    }
}
