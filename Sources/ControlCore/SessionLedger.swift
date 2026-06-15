import Foundation

/// The single source of truth for all live session state. A pure value
/// type — every transition is a function of `(ledger, event, ts) → ledger'`.
/// No clocks, no I/O — the `at:` timestamp comes from the envelope's `ts`
/// per docs/design/protocol.md §5.5.
///
/// Implements the `SessionLedger` reducer specified in
/// docs/design/protocol.md §5.4 (stage algebra + transition table) and
/// §5.5 (reducer-signature requirements: deterministic, idempotent for
/// terminal events, out-of-order tolerant, unknown-session-tolerant).
public struct SessionLedger: Sendable, Equatable {
    /// Sessions currently tracked, keyed by composite identity.
    public private(set) var records: [SessionIdentity: SessionRecord]

    public init(records: [SessionIdentity: SessionRecord] = [:]) {
        self.records = records
    }

    // MARK: - Public reducer surface

    /// Applies a single control event and returns the new ledger. Pure
    /// with respect to event input and the supplied timestamp; reads no
    /// clocks. The timestamp is the envelope's `ts` per §5.5.
    public func applying(_ event: ControlEvent, at timestamp: Date) -> SessionLedger {
        var copy = self
        copy.applyInPlace(event, at: timestamp)
        return copy
    }

    /// In-place sibling of `applying(_:at:)`. Use this from hot paths
    /// that already own a mutable ledger.
    public mutating func apply(_ event: ControlEvent, at timestamp: Date) {
        applyInPlace(event, at: timestamp)
    }

    /// Removes a single session from the ledger. This is the eviction
    /// primitive used by the Mac's reflective-grace reaper
    /// (`MonitorState.reapCompleted`) AFTER a `completed` row has been visible
    /// for its grace window (§5.4 ‡). It is deliberately NOT a `ControlEvent`:
    /// eviction is a Mac-local lifecycle action, never a wire event, so the
    /// 9-kind vocabulary (§5.3) stays frozen. Pure and clock-free (§5.5);
    /// removing an absent record is a no-op, so it is idempotent and
    /// unknown-session-tolerant.
    public func evicting(_ id: SessionIdentity) -> SessionLedger {
        var copy = self
        copy.records[id] = nil
        return copy
    }

    /// In-place sibling of `evicting(_:)`.
    public mutating func evict(_ id: SessionIdentity) {
        records[id] = nil
    }

    // MARK: - Transition table (docs/design/protocol.md §5.4)

    private mutating func applyInPlace(_ event: ControlEvent, at timestamp: Date) {
        let id = event.sessionID

        switch event {
        case .sessionStarted(let payload):
            applySessionStarted(payload, at: timestamp)

        case .activityProgressed(let payload):
            guard var record = records[id] else { return }
            record.summary = payload.summary
            record.stage = preservedStage(
                current: record.stage,
                requested: payload.stage
            )
            if let focus = payload.focus { record.focus = focus }
            record.updatedAt = timestamp
            records[id] = record

        case .approvalRequested(let payload):
            guard var record = records[id] else { return }
            if record.pendingApprovalID == payload.approvalID
                && record.stage == .awaitingApproval {
                // Idempotent refresh: same approval re-announced.
                record.pendingApproval = payload.prompt
                record.updatedAt = timestamp
                records[id] = record
                return
            }
            record.pendingApproval = payload.prompt
            record.pendingApprovalID = payload.approvalID
            // A new approval supersedes any pending choice
            // (§5.4 cross-clearing rule).
            record.pendingChoice = nil
            record.pendingChoiceID = nil
            record.stage = .awaitingApproval
            record.updatedAt = timestamp
            records[id] = record

        case .choiceRequested(let payload):
            guard var record = records[id] else { return }
            if record.pendingChoiceID == payload.choiceID
                && record.stage == .awaitingChoice {
                // Idempotent refresh: same choice re-announced.
                record.pendingChoice = payload.prompt
                record.updatedAt = timestamp
                records[id] = record
                return
            }
            record.pendingChoice = payload.prompt
            record.pendingChoiceID = payload.choiceID
            // A new choice supersedes any pending approval
            // (§5.4 cross-clearing rule).
            record.pendingApproval = nil
            record.pendingApprovalID = nil
            record.stage = .awaitingChoice
            record.updatedAt = timestamp
            records[id] = record

        case .approvalResolved(let payload):
            guard var record = records[id] else { return }
            // Only fire transition if this resolution matches the pending
            // approval (or no approval is pending — late resolves are
            // tolerated, see §5.5 "out-of-order tolerant").
            if record.pendingApprovalID == nil
                || record.pendingApprovalID == payload.approvalID
            {
                record.pendingApproval = nil
                record.pendingApprovalID = nil
                if record.stage == .awaitingApproval {
                    record.stage = .running
                }
            }
            if let summary = payload.summary { record.summary = summary }
            record.updatedAt = timestamp
            records[id] = record

        case .choiceResolved(let payload):
            guard var record = records[id] else { return }
            if record.pendingChoiceID == nil
                || record.pendingChoiceID == payload.choiceID
            {
                record.pendingChoice = nil
                record.pendingChoiceID = nil
                if record.stage == .awaitingChoice {
                    record.stage = .running
                }
            }
            if let summary = payload.summary { record.summary = summary }
            record.updatedAt = timestamp
            records[id] = record

        case .sessionCompleted(let payload):
            // §5.4: BOTH completion kinds drive the row to `completed` and keep
            // it. A turn boundary (`kind == .turn`, the `Stop`/`SubagentStop`
            // hooks) keeps the row so the next prompt can resume it; a
            // whole-session end (`kind == .session`, the `SessionEnd` hook) is
            // ALSO kept here, so the user gets a uniform "reflective" view of
            // the finished session before it disappears. Eviction is NOT done
            // in the reducer — it is a clock-driven app-layer sweep
            // (`SessionLedger.evict(_:)` via `MonitorState.reapCompleted`)
            // after a grace window, because the reducer is clock-free (§5.5)
            // and `SessionEnd` is unreliable anyway (§4 item 8), so a
            // timer-driven reaper is the single cleanup path for both kinds.
            guard var record = records[id] else { return }
            // §5.5 idempotency: replaying a `session_completed` against an
            // already-completed session is a no-op apart from a summary
            // refresh.
            let alreadyCompleted = record.stage == .completed
            record.summary = payload.summary
            record.stage = .completed
            if let interrupted = payload.interrupted {
                record.interrupted = interrupted
            }
            if !alreadyCompleted {
                // Clear any pending interactions on first completion.
                record.pendingApproval = nil
                record.pendingApprovalID = nil
                record.pendingChoice = nil
                record.pendingChoiceID = nil
            }
            record.updatedAt = timestamp
            records[id] = record

        case .focusUpdated(let payload):
            // Out-of-order tolerant per §5.5: a focus update on a
            // completed session is still merged.
            guard var record = records[id] else { return }
            record.focus = payload.focus
            record.updatedAt = timestamp
            records[id] = record

        case .agentMetadataMerged(let payload):
            guard var record = records[id] else { return }
            record.agentMetadata = payload.agentPayload
            record.updatedAt = timestamp
            records[id] = record
        }
    }

    // MARK: - Helpers

    /// The actionable-state-preservation rule from §5.4: if the session
    /// is currently awaiting approval or choice and the incoming activity
    /// asks for `running`, preserve the waiting stage. Any non-`running`
    /// requested stage advances normally (including back-to-running via
    /// `completed` or an explicit waiting-stage refresh).
    private func preservedStage(
        current: SessionStage,
        requested: SessionStage
    ) -> SessionStage {
        switch current {
        case .awaitingApproval, .awaitingChoice:
            return requested == .running ? current : requested
        case .running, .completed:
            return requested
        }
    }

    /// §5.4 `session_started` row. Covers three cases:
    ///   * no record yet     → insert as `initial_stage`
    ///   * running/completed → upsert, preserve `firstSeenAt`, reset
    ///                          interrupted/pending if previously
    ///                          completed
    ///   * awaiting_*        → "warn, treat as new session": refresh
    ///                          fields, clear pending interactions, and
    ///                          reset stage to the payload's
    ///                          `initial_stage`. Preserves `firstSeenAt`
    ///                          for traceability across the warn.
    private mutating func applySessionStarted(
        _ payload: SessionStartedPayload,
        at timestamp: Date
    ) {
        guard var existing = records[payload.sessionID] else {
            records[payload.sessionID] = SessionRecord(
                id: payload.sessionID,
                stage: payload.initialStage,
                title: payload.title,
                summary: payload.summary,
                firstSeenAt: timestamp,
                updatedAt: timestamp,
                focus: payload.focus
            )
            return
        }

        existing.title = payload.title
        existing.summary = payload.summary
        if let focus = payload.focus { existing.focus = focus }

        switch existing.stage {
        case .running:
            // Live session, fields refreshed; stage left alone.
            break
        case .completed:
            // Re-open the session as the new payload requests.
            existing.stage = payload.initialStage
            existing.interrupted = false
            existing.pendingApproval = nil
            existing.pendingApprovalID = nil
            existing.pendingChoice = nil
            existing.pendingChoiceID = nil
        case .awaitingApproval, .awaitingChoice:
            // §5.4 "(warn, treat as new session)" — the old waiting
            // prompt is dropped, stage resets to the new
            // `initial_stage`.
            existing.stage = payload.initialStage
            existing.interrupted = false
            existing.pendingApproval = nil
            existing.pendingApprovalID = nil
            existing.pendingChoice = nil
            existing.pendingChoiceID = nil
        }

        existing.updatedAt = timestamp
        records[payload.sessionID] = existing
    }
}
