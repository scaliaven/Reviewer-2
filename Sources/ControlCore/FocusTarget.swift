import Foundation

/// Terminal / IDE focus hints, used by the Mac app to jump back to the
/// originating window or pane when the user taps a session row.
///
/// Implements the `FocusTarget` struct named in
/// docs/design/protocol.md §5.1 (clean-room rename of the prior art's
/// `JumpTarget`).
public struct FocusTarget: Codable, Sendable, Equatable {
    public var terminalApp: String?
    public var tty: String?
    public var workspace: String?
    public var paneTitle: String?

    public init(
        terminalApp: String? = nil,
        tty: String? = nil,
        workspace: String? = nil,
        paneTitle: String? = nil
    ) {
        self.terminalApp = terminalApp
        self.tty = tty
        self.workspace = workspace
        self.paneTitle = paneTitle
    }

    private enum CodingKeys: String, CodingKey {
        case terminalApp = "terminal_app"
        case tty
        case workspace
        case paneTitle = "pane_title"
    }
}
