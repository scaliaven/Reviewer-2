import Foundation

/// User-facing payload of an `approval_requested` event: title, summary,
/// affected path, an optional expandable detail body, button labels, optional
/// suggested rule updates.
///
/// Implements the `ApprovalPrompt` struct named in
/// docs/design/protocol.md §5.1 (clean-room rename of the prior art's
/// `PermissionRequest`).
public struct ApprovalPrompt: Codable, Sendable, Equatable {
    public var title: String
    public var summary: String
    public var affectedPath: String?
    /// Full, capped "what you're approving" detail — the command, diff, or
    /// content the tool would run, for the island's expandable view (Issue 4).
    /// Built by the agent adapter (`HookEventMapper.toolBody`); the reducer and
    /// wire layer treat it as opaque text. Optional so the wire stays
    /// backward-compatible (encoders omit it when nil).
    public var body: String?
    public var primaryLabel: String
    public var secondaryLabel: String
    public var suggestions: [String]

    public init(
        title: String,
        summary: String,
        affectedPath: String? = nil,
        body: String? = nil,
        primaryLabel: String,
        secondaryLabel: String,
        suggestions: [String] = []
    ) {
        self.title = title
        self.summary = summary
        self.affectedPath = affectedPath
        self.body = body
        self.primaryLabel = primaryLabel
        self.secondaryLabel = secondaryLabel
        self.suggestions = suggestions
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case summary
        case affectedPath = "affected_path"
        case body
        case primaryLabel = "primary_label"
        case secondaryLabel = "secondary_label"
        case suggestions
    }
}
