import Foundation
import ControlCore

/// A view-ready projection of a session's pending approval — the data the
/// Companion's approval card renders.
///
/// Platform-neutral (no SwiftUI / UIKit) so it is exercised by `swift test`
/// on macOS. It is a *pure derivation* of a `SessionRecord`'s
/// `pendingApproval` / `pendingApprovalID` (docs/design/protocol.md §5.1,
/// §5.5) — building one never mutates ledger state.
///
/// The card carries the `approvalID` so the user's decision can be bound
/// back to the exact in-flight approval by id, not by terminal keystroke
/// (docs/design/protocol.md §5.8 / pairing.md §5.8).
public struct ApprovalCardModel: Identifiable, Sendable, Equatable {

    /// Stable identity for SwiftUI lists: the approval id is unique per
    /// in-flight approval.
    public var id: String { approvalID }

    public let sessionID: SessionIdentity
    public let approvalID: String
    public let title: String
    public let summary: String
    public let affectedPath: String?
    public let primaryLabel: String
    public let secondaryLabel: String
    public let suggestions: [String]
    /// Full, capped "what you're approving" detail — the command, diff, or
    /// content the tool would run — for the card's expandable view. `nil`
    /// when the agent adapter supplied no body (the disclosure is then hidden).
    public let body: String?

    /// Builds a card from a record, or returns `nil` when the record has no
    /// pending approval (no `pendingApproval` prompt or no
    /// `pendingApprovalID`). This keeps the card and the resolve path in
    /// lockstep: a card exists exactly when an `approval_id` exists to
    /// resolve against.
    public init?(record: SessionRecord) {
        guard let prompt = record.pendingApproval,
              let approvalID = record.pendingApprovalID
        else { return nil }
        self.sessionID = record.id
        self.approvalID = approvalID
        self.title = prompt.title
        self.summary = prompt.summary
        self.affectedPath = prompt.affectedPath
        self.primaryLabel = prompt.primaryLabel
        self.secondaryLabel = prompt.secondaryLabel
        self.suggestions = prompt.suggestions
        self.body = prompt.body
    }
}
