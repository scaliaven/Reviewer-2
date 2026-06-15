import Foundation

/// Payload for `event.kind = "choice_requested"`: the agent posed a
/// multi-choice question.
///
/// Implements the `choice_requested` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct ChoiceRequestPayload: Codable, Sendable, Equatable {
    public var sessionID: SessionIdentity
    public var choiceID: String
    public var prompt: ChoicePrompt

    public init(sessionID: SessionIdentity, choiceID: String, prompt: ChoicePrompt) {
        self.sessionID = sessionID
        self.choiceID = choiceID
        self.prompt = prompt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case choiceID = "choice_id"
        case prompt
    }
}
