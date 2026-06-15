import Foundation

/// The set of upstream agents whose hooks the Control Tower can adapt.
///
/// v1 only ships with the `.claudeCode` adapter; the other cases are
/// declared up front so that the on-wire `agent` discriminator can be
/// extended without breaking the JSON shape later.
///
/// Implements the `AgentKind` enum named in
/// docs/design/protocol.md §5.1 (naming map).
public enum AgentKind: String, Codable, Sendable, CaseIterable {
    case claudeCode = "claude_code"
    case codex
    case cursor
    case gemini
    case kimi
    case openCode = "open_code"
}
