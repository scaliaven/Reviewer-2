import Foundation

/// Outcome of an `approval_resolved` event.
///
/// Implements the outcome enum named in
/// docs/design/protocol.md §5.3 ("`allow_once | allow_always | deny |
/// resolved_elsewhere`").
public enum ApprovalOutcome: String, Codable, Sendable, Equatable, CaseIterable {
    case allowOnce = "allow_once"
    case allowAlways = "allow_always"
    case deny
    case resolvedElsewhere = "resolved_elsewhere"
}
