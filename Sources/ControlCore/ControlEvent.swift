import Foundation

/// The 9-kind control-plane event vocabulary that flows inside an `event`
/// envelope. Each case carries the typed payload struct defined under
/// `Sources/ControlCore/Events/`.
///
/// Implements the event-vocabulary table in
/// docs/design/protocol.md §5.3, with the wire shape specified in
/// docs/design/protocol.md §5.2 (discriminator under `kind`, payload
/// fields flattened alongside it).
public enum ControlEvent: Sendable, Equatable {
    case sessionStarted(SessionStartedPayload)
    case activityProgressed(ActivityPayload)
    case approvalRequested(ApprovalRequestPayload)
    case choiceRequested(ChoiceRequestPayload)
    case approvalResolved(ApprovalResolvedPayload)
    case choiceResolved(ChoiceResolvedPayload)
    case sessionCompleted(SessionCompletedPayload)
    case focusUpdated(FocusUpdatedPayload)
    case agentMetadataMerged(AgentMetadataPayload)

    /// Wire-level `kind` string for this event.
    public var kindString: String {
        switch self {
        case .sessionStarted: return "session_started"
        case .activityProgressed: return "activity_progressed"
        case .approvalRequested: return "approval_requested"
        case .choiceRequested: return "choice_requested"
        case .approvalResolved: return "approval_resolved"
        case .choiceResolved: return "choice_resolved"
        case .sessionCompleted: return "session_completed"
        case .focusUpdated: return "focus_updated"
        case .agentMetadataMerged: return "agent_metadata_merged"
        }
    }

    /// Identity of the session this event applies to. Lifted to the top
    /// level so the reducer can dispatch without unpacking each case.
    public var sessionID: SessionIdentity {
        switch self {
        case .sessionStarted(let p): return p.sessionID
        case .activityProgressed(let p): return p.sessionID
        case .approvalRequested(let p): return p.sessionID
        case .choiceRequested(let p): return p.sessionID
        case .approvalResolved(let p): return p.sessionID
        case .choiceResolved(let p): return p.sessionID
        case .sessionCompleted(let p): return p.sessionID
        case .focusUpdated(let p): return p.sessionID
        case .agentMetadataMerged(let p): return p.sessionID
        }
    }
}

// MARK: - Codable

extension ControlEvent: Codable {
    private enum DiscriminatorKey: String, CodingKey {
        case kind
    }

    public init(from decoder: Decoder) throws {
        let kindContainer = try decoder.container(keyedBy: DiscriminatorKey.self)
        let kind = try kindContainer.decode(String.self, forKey: .kind)
        switch kind {
        case "session_started":
            self = .sessionStarted(try SessionStartedPayload(from: decoder))
        case "activity_progressed":
            self = .activityProgressed(try ActivityPayload(from: decoder))
        case "approval_requested":
            self = .approvalRequested(try ApprovalRequestPayload(from: decoder))
        case "choice_requested":
            self = .choiceRequested(try ChoiceRequestPayload(from: decoder))
        case "approval_resolved":
            self = .approvalResolved(try ApprovalResolvedPayload(from: decoder))
        case "choice_resolved":
            self = .choiceResolved(try ChoiceResolvedPayload(from: decoder))
        case "session_completed":
            self = .sessionCompleted(try SessionCompletedPayload(from: decoder))
        case "focus_updated":
            self = .focusUpdated(try FocusUpdatedPayload(from: decoder))
        case "agent_metadata_merged":
            self = .agentMetadataMerged(try AgentMetadataPayload(from: decoder))
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: kindContainer.codingPath,
                    debugDescription: "Unknown event kind: \(kind)"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var kindContainer = encoder.container(keyedBy: DiscriminatorKey.self)
        try kindContainer.encode(kindString, forKey: .kind)
        switch self {
        case .sessionStarted(let p): try p.encode(to: encoder)
        case .activityProgressed(let p): try p.encode(to: encoder)
        case .approvalRequested(let p): try p.encode(to: encoder)
        case .choiceRequested(let p): try p.encode(to: encoder)
        case .approvalResolved(let p): try p.encode(to: encoder)
        case .choiceResolved(let p): try p.encode(to: encoder)
        case .sessionCompleted(let p): try p.encode(to: encoder)
        case .focusUpdated(let p): try p.encode(to: encoder)
        case .agentMetadataMerged(let p): try p.encode(to: encoder)
        }
    }
}
