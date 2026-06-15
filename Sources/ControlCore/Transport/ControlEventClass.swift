import Foundation

/// Maps each `ControlEvent` kind onto the §5.11 `event_class` byte that
/// labels the wire frame carrying it on the Mac↔iPhone Pairing.
///
/// `event_class` is byte 0 of every `FrameCodec` frame — the ONE byte the
/// Hub reads to route and bucket telemetry without ever decrypting
/// (docs/design/pairing.md §5.4, §5.11). It is a routing/telemetry hint,
/// **not** the authoritative event type: the decrypted `HookEnvelope`
/// carries the canonical `ControlEvent.kind`. This mapping therefore
/// collapses the 9-kind reducer vocabulary (`ControlEvent`) onto the small
/// reserved class set, choosing the class whose documented *intent* matches
/// each event.
///
/// The choices here are pinned to the §5.11 sub-table (and consistent with
/// the committed cross-runtime KAT, which seals an approval decision under
/// `0x21`):
///
/// | ControlEvent kind                                    | class  | dir          |
/// | ---------------------------------------------------- | ------ | ------------ |
/// | session_started / activity_progressed /              | `0x10` | Host→Comp    |
/// |   focus_updated / agent_metadata_merged              |        |              |
/// | approval_requested / choice_requested                | `0x13` | Host→Comp    |
/// | session_completed                                    | `0x14` | Host→Comp    |
/// | approval_resolved / choice_resolved                  | `0x21` | Comp→Host    |
public enum ControlEventClass {

    /// Heartbeat / RESUME / RESET control frames (both directions). Not a
    /// `ControlEvent`; carried as a transport control frame (§5.7).
    public static let control: UInt8 = 0x01

    /// Host→Companion session-state update: lifecycle, activity, focus, and
    /// agent-metadata merges replicated to the Companion mirror (§5.11 0x10,
    /// broadened from "assistant text delta" to the reducer's state stream).
    public static let sessionUpdate: UInt8 = 0x10

    /// Host→Companion user-attention prompt — an approval *or* a choice
    /// request the user must answer (§5.11 0x13). Both ride this class; the
    /// envelope's event kind disambiguates approval vs choice.
    public static let attentionRequested: UInt8 = 0x13

    /// Host→Companion session ended / idle (§5.11 0x14).
    public static let sessionEnded: UInt8 = 0x14

    /// Companion→Host user decision — an approval resolution *or* a choice
    /// resolution (§5.11 0x21). Both ride this class; the envelope's event
    /// kind disambiguates. Matches the committed KAT vector.
    public static let userDecision: UInt8 = 0x21

    /// The `event_class` byte for a `ControlEvent` placed on the wire.
    public static func eventClass(for event: ControlEvent) -> UInt8 {
        switch event {
        case .sessionStarted, .activityProgressed, .focusUpdated, .agentMetadataMerged:
            return sessionUpdate          // 0x10 — Host→Companion state stream
        case .approvalRequested, .choiceRequested:
            return attentionRequested     // 0x13 — Host→Companion wake-the-user
        case .sessionCompleted:
            return sessionEnded           // 0x14 — Host→Companion
        case .approvalResolved, .choiceResolved:
            return userDecision           // 0x21 — Companion→Host decision
        }
    }

    /// The frame direction a `ControlEvent` travels in on the Mac↔iPhone
    /// Pairing. User decisions originate on the Companion (→Host); every
    /// other event is Host state replicated down to the Companion. Provided
    /// for telemetry/labelling — the live `CompanionLink` uses the pairing's
    /// own `sealDirection`/`openDirection`, which it already holds.
    public static func direction(for event: ControlEvent) -> FrameCodec.Direction {
        switch event {
        case .approvalResolved, .choiceResolved:
            return .companionToHost
        case .sessionStarted, .activityProgressed, .approvalRequested,
             .choiceRequested, .sessionCompleted, .focusUpdated, .agentMetadataMerged:
            return .hostToCompanion
        }
    }
}
