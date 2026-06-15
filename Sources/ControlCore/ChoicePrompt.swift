import Foundation

/// User-facing payload of a `choice_requested` event: a multi-option
/// question posed by the agent.
///
/// Implements the `ChoicePrompt` struct named in
/// docs/design/protocol.md §5.1 (clean-room rename of the prior art's
/// `QuestionPrompt`).
public struct ChoicePrompt: Codable, Sendable, Equatable {
    public var title: String
    public var summary: String
    public var options: [String]

    public init(title: String, summary: String, options: [String]) {
        self.title = title
        self.summary = summary
        self.options = options
    }
}
