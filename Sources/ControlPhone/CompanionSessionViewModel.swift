import Foundation
import ControlCore

/// A pure projection of a `SessionLedger` for the Companion (iPhone) UI.
///
/// This is platform-neutral on purpose (no `#if os(iOS)`, no SwiftUI, no
/// ActivityKit) so it compiles and is exercised by `swift test` on the
/// macOS CI runner. The iOS app layer (phase 3) will wrap this in an
/// `@Observable`/`ObservableObject` shell; the projection logic lives here.
///
/// Design rule (docs/design/protocol.md §5.5): there is exactly **one**
/// mutation surface — the reducer `SessionLedger.apply(_:at:)`. This view
/// model therefore does two things and only two things:
///
///   1. Read-only projections of the ledger (ordered list, attention
///      sublist, lookup by id).
///   2. Turn a user decision (tap "Allow", pick choice option N) into a
///      `ControlEvent` value — an `.approvalResolved` / `.choiceResolved`
///      — for a transport to seal and send. It does **not** apply that
///      event to a local ledger itself; the authoritative ledger advances
///      only when the resolved event comes back through the reducer
///      (mirroring §5.5: "User-driven mutations ... are modelled as the
///      adapter synthesizing an `approval_resolved` event and feeding it
///      through `apply`. There is no second mutation surface.").
public struct CompanionSessionViewModel: Sendable, Equatable {

    /// The ledger this view model projects. Replaced wholesale whenever a
    /// fresh snapshot arrives from the Host (one-way replication). The
    /// view model never mutates it in place.
    public private(set) var ledger: SessionLedger

    public init(ledger: SessionLedger = SessionLedger()) {
        self.ledger = ledger
    }

    /// Adopts a new ledger snapshot from the Host. This is replication, not
    /// a mutation surface: the view model is a mirror of the Host's
    /// authoritative state (docs/design/protocol.md §2.5 / §5.5).
    public mutating func adopt(_ ledger: SessionLedger) {
        self.ledger = ledger
    }

    // MARK: - Read-only projections

    /// All sessions in deterministic display order (attention-first, then
    /// `updatedAt` descending) — see `Sequence.attentionOrdered()` in
    /// ControlCore (docs/design/protocol.md §2.4).
    public var orderedSessions: [SessionRecord] {
        ledger.orderedRecords
    }

    /// The attention-filtered sublist: only sessions blocking on the user
    /// (`awaitingApproval` / `awaitingChoice`), in the same order. This is
    /// the Companion's "needs you" list.
    public var attentionSessions: [SessionRecord] {
        ledger.attentionRecords
    }

    /// True when at least one session needs the user right now.
    public var hasAttentionItems: Bool {
        !attentionSessions.isEmpty
    }

    /// Looks up a record by its composite identity.
    public func session(_ id: SessionIdentity) -> SessionRecord? {
        ledger.records[id]
    }

    /// The derived approval card for a session, or `nil` when the session
    /// has no pending approval (see `ApprovalCardModel`).
    public func approvalCard(for id: SessionIdentity) -> ApprovalCardModel? {
        session(id).flatMap(ApprovalCardModel.init(record:))
    }

    // MARK: - User decisions → ControlEvent values (for a transport to seal)
    //
    // These produce events; they do NOT apply them. The caller hands the
    // returned event to the transport, which seals it (FrameCodec) and
    // sends it to the Host. The Host's reducer — the single mutation
    // surface — is what advances state.

    /// Builds the `.approvalResolved` event for a user's approval decision.
    ///
    /// Returns `nil` when the session has no pending approval (so a stale
    /// tap after the prompt already cleared produces no spurious event).
    /// The `approval_id` is taken from the record's `pendingApprovalID`,
    /// binding the decision to the exact in-flight approval (§5.8: bind by
    /// id, never by terminal keystroke).
    public func approvalDecision(
        for id: SessionIdentity,
        outcome: ApprovalOutcome,
        summary: String? = nil
    ) -> ControlEvent? {
        guard let record = session(id),
              let approvalID = record.pendingApprovalID,
              record.pendingApproval != nil
        else { return nil }
        return .approvalResolved(
            ApprovalResolvedPayload(
                sessionID: id,
                approvalID: approvalID,
                outcome: outcome,
                summary: summary
            )
        )
    }

    /// Builds the `.choiceResolved` event for a user's option selection.
    ///
    /// Returns `nil` when the session has no pending choice, or when
    /// `optionIndex` is out of range for the prompt's options — so a
    /// malformed selection never becomes a wire event.
    public func choiceDecision(
        for id: SessionIdentity,
        optionIndex: Int,
        summary: String? = nil
    ) -> ControlEvent? {
        guard let record = session(id),
              let choiceID = record.pendingChoiceID,
              let prompt = record.pendingChoice,
              prompt.options.indices.contains(optionIndex)
        else { return nil }
        return .choiceResolved(
            ChoiceResolvedPayload(
                sessionID: id,
                choiceID: choiceID,
                selection: .selected(optionIndex),
                summary: summary
            )
        )
    }

    /// Builds the "handled elsewhere" choice resolution (the user dealt
    /// with the prompt outside the app). Returns `nil` if no choice is
    /// pending.
    public func choiceResolvedElsewhere(
        for id: SessionIdentity,
        summary: String? = nil
    ) -> ControlEvent? {
        guard let record = session(id),
              let choiceID = record.pendingChoiceID,
              record.pendingChoice != nil
        else { return nil }
        return .choiceResolved(
            ChoiceResolvedPayload(
                sessionID: id,
                choiceID: choiceID,
                selection: .resolvedElsewhere,
                summary: summary
            )
        )
    }
}
