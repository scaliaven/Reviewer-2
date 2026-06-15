import Foundation

/// The four-value session stage algebra: a session is always exactly one
/// of `running`, `awaitingApproval`, `awaitingChoice`, or `completed`.
///
/// Implements the four-stage algebra defined in
/// docs/design/protocol.md §5.4.
public enum SessionStage: String, Codable, Sendable, Equatable, CaseIterable {
    case running
    case awaitingApproval = "awaiting_approval"
    case awaitingChoice = "awaiting_choice"
    case completed
}
