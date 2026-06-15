import Foundation
import Testing
@testable import ControlCore

/// Coverage for the §5.4 transition table cells with non-trivial
/// behaviour. Each test pins a `(from-stage, event)` pair and asserts
/// the resulting `SessionStage` and side effects.
@Suite("SessionLedger transitions")
struct SessionLedgerTransitionTests {

    // MARK: - Fixtures

    private let sessionID = SessionIdentity(
        host: "alex-mbp",
        agent: .claudeCode,
        agentLocalID: "session-1"
    )
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let t1 = Date(timeIntervalSince1970: 1_010)
    private let t2 = Date(timeIntervalSince1970: 1_020)
    private let t3 = Date(timeIntervalSince1970: 1_030)

    private func started(_ initialStage: SessionStage = .running) -> ControlEvent {
        .sessionStarted(
            SessionStartedPayload(
                sessionID: sessionID,
                agent: .claudeCode,
                title: "demo",
                summary: "started",
                initialStage: initialStage
            )
        )
    }

    private func approvalRequested(_ id: String = "approval-1") -> ControlEvent {
        .approvalRequested(
            ApprovalRequestPayload(
                sessionID: sessionID,
                approvalID: id,
                prompt: ApprovalPrompt(
                    title: "Run shell",
                    summary: "Claude wants to run `ls`.",
                    primaryLabel: "Allow once",
                    secondaryLabel: "Deny"
                )
            )
        )
    }

    private func choiceRequested(_ id: String = "choice-1") -> ControlEvent {
        .choiceRequested(
            ChoiceRequestPayload(
                sessionID: sessionID,
                choiceID: id,
                prompt: ChoicePrompt(
                    title: "Pick",
                    summary: "Which one?",
                    options: ["a", "b"]
                )
            )
        )
    }

    private func activity(_ stage: SessionStage, _ summary: String = "tick") -> ControlEvent {
        .activityProgressed(
            ActivityPayload(sessionID: sessionID, summary: summary, stage: stage)
        )
    }

    /// Defaults to `.turn`. Both completion kinds now leave a *present*
    /// `completed` row in the reducer — `.session` (SessionEnd) no longer
    /// self-evicts; the reflective-grace removal happens in the app layer via
    /// `SessionLedger.evict` (§5.5). The `kind:` tests pass `.session`
    /// explicitly to pin the summary-vs-stage difference.
    private func completed(
        _ kind: SessionCompletedPayload.Kind = .turn,
        interrupted: Bool? = nil
    ) -> ControlEvent {
        .sessionCompleted(
            SessionCompletedPayload(
                sessionID: sessionID,
                summary: "done",
                kind: kind,
                interrupted: interrupted
            )
        )
    }

    // MARK: - "no record yet" row

    @Test
    func ignoresActivityForUnknownSession() {
        var ledger = SessionLedger()
        ledger.apply(activity(.running), at: t0)
        #expect(ledger.records.isEmpty)
    }

    @Test
    func ignoresCompletedForUnknownSession() {
        var ledger = SessionLedger()
        ledger.apply(completed(), at: t0)
        #expect(ledger.records.isEmpty)
    }

    @Test
    func sessionStartedInsertsRecord() {
        var ledger = SessionLedger()
        ledger.apply(started(), at: t0)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.firstSeenAt == t0)
        #expect(record?.updatedAt == t0)
    }

    // MARK: - running row

    @Test
    func runningAdvancesViaActivityPayloadStage() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(activity(.awaitingApproval), at: t1)
        #expect(ledger.records[sessionID]?.stage == .awaitingApproval)
    }

    @Test
    func runningEntersAwaitingApproval() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingApprovalID == "approval-1")
    }

    @Test
    func runningEntersAwaitingChoice() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingChoice)
        #expect(record?.pendingChoiceID == "choice-1")
    }

    @Test
    func runningCompletesNormally() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        // A turn boundary leaves the row present and `completed`.
        ledger.apply(completed(.turn, interrupted: false), at: t1)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.interrupted == false)
    }

    // MARK: - "preserve stage if running" rule (positive cases)

    @Test
    func awaitingApprovalPreservesStageWhenActivityRequestsRunning() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(activity(.running, "tool finished"), at: t2)
        let record = ledger.records[sessionID]
        // Stage stays in awaiting_approval; summary updates.
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.summary == "tool finished")
        #expect(record?.pendingApprovalID == "approval-1")
    }

    @Test
    func awaitingChoicePreservesStageWhenActivityRequestsRunning() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        ledger.apply(activity(.running, "tool ran"), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingChoice)
        #expect(record?.pendingChoiceID == "choice-1")
        #expect(record?.summary == "tool ran")
    }

    // MARK: - "preserve stage if running" rule (negative cases)

    @Test
    func awaitingApprovalAdvancesIfActivityRequestsNonRunning() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        // A waiting activity payload should still advance stage.
        ledger.apply(activity(.awaitingChoice), at: t2)
        #expect(ledger.records[sessionID]?.stage == .awaitingChoice)
    }

    @Test
    func awaitingChoiceAdvancesIfActivityRequestsCompleted() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        ledger.apply(activity(.completed), at: t2)
        #expect(ledger.records[sessionID]?.stage == .completed)
    }

    // MARK: - Cross-clearing rules

    @Test
    func approvalSupersedesPendingChoice() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        ledger.apply(approvalRequested(), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingChoice == nil)
        #expect(record?.pendingChoiceID == nil)
        #expect(record?.pendingApprovalID == "approval-1")
    }

    @Test
    func choiceSupersedesPendingApproval() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(choiceRequested(), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingChoice)
        #expect(record?.pendingApproval == nil)
        #expect(record?.pendingApprovalID == nil)
        #expect(record?.pendingChoiceID == "choice-1")
    }

    // MARK: - Resolve transitions

    @Test
    func approvalResolvedWalksBackToRunning() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(
            .approvalResolved(
                ApprovalResolvedPayload(
                    sessionID: sessionID,
                    approvalID: "approval-1",
                    outcome: .allowOnce,
                    summary: "user allowed"
                )
            ),
            at: t2
        )
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.pendingApproval == nil)
        #expect(record?.summary == "user allowed")
    }

    @Test
    func approvalResolvedWithMismatchedIDPreservesPending() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested("approval-1"), at: t1)
        ledger.apply(
            .approvalResolved(
                ApprovalResolvedPayload(
                    sessionID: sessionID,
                    approvalID: "approval-other",
                    outcome: .deny
                )
            ),
            at: t2
        )
        let record = ledger.records[sessionID]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingApprovalID == "approval-1")
    }

    @Test
    func choiceResolvedWalksBackToRunning() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        ledger.apply(
            .choiceResolved(
                ChoiceResolvedPayload(
                    sessionID: sessionID,
                    choiceID: "choice-1",
                    selection: .selected(0)
                )
            ),
            at: t2
        )
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.pendingChoice == nil)
    }

    // MARK: - session_started from a waiting stage ("warn, treat as new")

    @Test
    func sessionStartedFromAwaitingApprovalClearsPendingAndResetsStage() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(started(.running), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.pendingApproval == nil)
        #expect(record?.pendingApprovalID == nil)
        // firstSeenAt preserved for traceability.
        #expect(record?.firstSeenAt == t0)
    }

    @Test
    func sessionStartedFromAwaitingChoiceClearsPendingAndResetsStage() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(choiceRequested(), at: t1)
        ledger.apply(started(.running), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.pendingChoice == nil)
        #expect(record?.pendingChoiceID == nil)
        #expect(record?.firstSeenAt == t0)
    }

    // MARK: - completed row

    @Test
    func completedReopensOnNewSessionStarted() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        // Turn completion keeps the row, so a later `session_started`
        // re-opens it in place and preserves `firstSeenAt`.
        ledger.apply(completed(.turn, interrupted: true), at: t1)
        ledger.apply(started(.running), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.interrupted == false)
        #expect(record?.firstSeenAt == t0)
    }

    // MARK: - session_end keeps a completed row (§5.4 `session_completed`)

    @Test
    func sessionEndKeepsCompletedRow() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        // A whole-session end (SessionEnd) now drives the row to `completed`
        // and KEEPS it, same as a turn boundary — so the user sees the
        // session finish. The clock-driven reaper removes it later (§5.4 ‡).
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.updatedAt == t1)
    }

    @Test
    func sessionEndWhileAwaitingApprovalClearsPending() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(completed(.session), at: t2)
        // Completion clears the pending interaction but keeps the row visible.
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.pendingApproval == nil)
        #expect(record?.pendingApprovalID == nil)
    }

    @Test
    func sessionEndForUnknownSessionIsNoOp() {
        var ledger = SessionLedger()
        ledger.apply(completed(.session), at: t0)
        // No row to complete — and the reducer never creates one on a leaf.
        #expect(ledger.records.isEmpty)
    }

    @Test
    func sessionEndIsIdempotentApartFromSummaryRefresh() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        // Replaying the end against an already-completed session keeps it
        // `completed`; only the summary/updatedAt refresh (§5.5).
        ledger.apply(completed(.session), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.updatedAt == t2)
    }

    @Test
    func leafEventsAfterSessionEndStillMergeOntoCompletedRow() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        // Out-of-order leaves now find a (kept) completed record and merge
        // onto it (§5.5 out-of-order tolerance) without resurrecting a
        // running stage — focus updates apply, the stage stays `completed`.
        ledger.apply(
            .focusUpdated(
                FocusUpdatedPayload(
                    sessionID: sessionID,
                    focus: FocusTarget(terminalApp: "Ghostty", tty: "/dev/ttys003")
                )
            ),
            at: t3
        )
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.focus?.terminalApp == "Ghostty")
    }

    @Test
    func sessionStartedAfterSessionEndReopensRowInPlace() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        // The row was kept (not evicted), so a resume re-opens it in place and
        // preserves the original `firstSeenAt` — same as a turn-boundary
        // resume (`completedReopensOnNewSessionStarted`).
        ledger.apply(started(.running), at: t2)
        let record = ledger.records[sessionID]
        #expect(record?.stage == .running)
        #expect(record?.firstSeenAt == t0)
    }

    // MARK: - app-layer eviction primitive (§5.5; reflective-grace reaper)

    @Test
    func evictRemovesACompletedRow() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        ledger.evict(sessionID)
        // `evict` is the single mutation surface the app-layer reaper uses to
        // drop a finished row once its grace window elapses.
        #expect(ledger.records[sessionID] == nil)
    }

    @Test
    func evictIsIdempotentAndUnknownSessionTolerant() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.evict(sessionID)              // running row removed too — caller's choice
        ledger.evict(sessionID)              // replay: no-op
        let other = SessionIdentity(host: "h", agent: .codex, agentLocalID: "x")
        ledger.evict(other)                  // absent record: no-op
        #expect(ledger.records.isEmpty)
    }

    @Test
    func evictingReturnsACopyAndLeavesTheOriginal() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.session), at: t1)
        let pruned = ledger.evicting(sessionID)
        // Value-type, non-mutating sibling: the original still holds the row.
        #expect(pruned.records[sessionID] == nil)
        #expect(ledger.records[sessionID] != nil)
    }

    @Test
    func staleCompletedIDsSelectsOnlyAgedCompletedRows() {
        var ledger = SessionLedger()
        // A running row (never stale) ...
        ledger.apply(started(.running), at: t0)
        // ... plus a second session completed at t1.
        let done = SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: "session-2")
        ledger.apply(
            .sessionStarted(
                SessionStartedPayload(
                    sessionID: done, agent: .claudeCode, title: "demo-2",
                    summary: "started", initialStage: .running
                )
            ),
            at: t0
        )
        ledger.apply(
            .sessionCompleted(
                SessionCompletedPayload(sessionID: done, summary: "done", kind: .session, interrupted: nil)
            ),
            at: t1
        )
        // Cutoff strictly after t1 selects the completed row; the running one
        // is excluded regardless of age.
        #expect(ledger.staleCompletedIDs(before: t2) == [done])
        // Cutoff at/just before t1's completion selects nothing.
        #expect(ledger.staleCompletedIDs(before: t1).isEmpty)
    }

    @Test
    func focusUpdatedAppliesOnCompletedSession() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(), at: t1)
        ledger.apply(
            .focusUpdated(
                FocusUpdatedPayload(
                    sessionID: sessionID,
                    focus: FocusTarget(terminalApp: "Ghostty", tty: "/dev/ttys003")
                )
            ),
            at: t2
        )
        let record = ledger.records[sessionID]
        #expect(record?.stage == .completed)
        #expect(record?.focus?.terminalApp == "Ghostty")
    }

    @Test
    func agentMetadataMergedAttachesPayload() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(
            .agentMetadataMerged(
                AgentMetadataPayload(
                    sessionID: sessionID,
                    agent: .claudeCode,
                    agentPayload: .object(["x": .integer(7)])
                )
            ),
            at: t1
        )
        let record = ledger.records[sessionID]
        guard case .object(let dict) = record?.agentMetadata,
              case .integer(let value) = dict["x"]
        else {
            Issue.record("expected metadata x=7"); return
        }
        #expect(value == 7)
    }

    // MARK: - Idempotency & out-of-order tolerance (§5.5)

    @Test
    func replayingSessionCompletedIsIdempotent() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(completed(.turn, interrupted: true), at: t1)
        let first = ledger.records[sessionID]
        ledger.apply(completed(.turn, interrupted: true), at: t2)
        let second = ledger.records[sessionID]
        #expect(first?.stage == .completed)
        #expect(second?.stage == .completed)
        #expect(second?.interrupted == true)
        // updatedAt may shift but the rest is unchanged.
        #expect(first?.pendingApproval == second?.pendingApproval)
    }

    @Test
    func lateApprovalResolvedAfterCompletionIsTolerated() {
        var ledger = SessionLedger()
        ledger.apply(started(.running), at: t0)
        ledger.apply(approvalRequested(), at: t1)
        ledger.apply(completed(), at: t2)
        // An out-of-order resolved arriving after completion: §5.5 says
        // tolerate it (no crash, no spurious stage change away from
        // completed).
        ledger.apply(
            .approvalResolved(
                ApprovalResolvedPayload(
                    sessionID: sessionID,
                    approvalID: "approval-1",
                    outcome: .allowOnce
                )
            ),
            at: t3
        )
        #expect(ledger.records[sessionID]?.stage == .completed)
    }

    @Test
    func reducerIsPureFunctionalForm() {
        let ledger = SessionLedger()
        let next = ledger.applying(started(.running), at: t0)
        // Original ledger unchanged; new one carries the record.
        #expect(ledger.records.isEmpty)
        #expect(next.records[sessionID]?.stage == .running)
    }
}
