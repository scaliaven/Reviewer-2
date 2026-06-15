import Foundation

/// Payload for `event.kind = "session_completed"`: a turn ended **or** the
/// whole session ended. The `kind` field distinguishes the two.
///
/// Implements the `session_completed` row of the event vocabulary in
/// docs/design/protocol.md §5.3.
public struct SessionCompletedPayload: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case turn
        case session
    }

    public var sessionID: SessionIdentity
    public var summary: String
    public var kind: Kind
    public var interrupted: Bool?

    public init(
        sessionID: SessionIdentity,
        summary: String,
        kind: Kind,
        interrupted: Bool? = nil
    ) {
        self.sessionID = sessionID
        self.summary = summary
        self.kind = kind
        self.interrupted = interrupted
    }

    // Note: the spec §5.3 lists this payload as carrying `kind:
    // "turn"|"session"`. The envelope's outer discriminator is also
    // called `kind`, and event payloads are flattened into the same
    // JSON object as the discriminator (§5.2 example shape). To avoid
    // the collision the wire spelling here is `completion_kind`;
    // the Swift-side property name preserves the §5.3 wording.
    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case summary
        case kind = "completion_kind"
        case interrupted
    }
}
