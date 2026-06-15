import Foundation
import Testing
@testable import ControlCore

/// Tests for the read-only projection conveniences in
/// `Sources/ControlCore/SessionProjection.swift`:
///
/// - `SessionStage.requiresAttention` (docs/design/protocol.md §2.4: true
///   for the two waiting stages),
/// - `SessionRecord.requiresAttention` (same predicate lifted to a record),
/// - deterministic `attentionOrdered()` / `orderedRecords` /
///   `attentionRecords` (attention-first, then `updatedAt` descending,
///   then a total tie-break on identity).
///
/// These projections never mutate ledger state — all mutation continues to
/// flow through the single reducer surface (§5.5).
@Suite("Session projections")
struct SessionProjectionTests {

    // MARK: - requiresAttention on the stage algebra

    @Test
    func stageRequiresAttentionOnlyForWaitingStages() {
        #expect(SessionStage.awaitingApproval.requiresAttention)
        #expect(SessionStage.awaitingChoice.requiresAttention)
        #expect(!SessionStage.running.requiresAttention)
        #expect(!SessionStage.completed.requiresAttention)
    }

    @Test
    func everyStageHasADefinedAttentionValue() {
        // CaseIterable guard: if a fifth stage is ever added, this forces
        // a deliberate decision about its attention semantics.
        for stage in SessionStage.allCases {
            let expected = (stage == .awaitingApproval || stage == .awaitingChoice)
            #expect(stage.requiresAttention == expected)
        }
    }

    @Test
    func recordRequiresAttentionMirrorsStage() {
        let waiting = Self.record(localID: "a", stage: .awaitingApproval, updatedAt: 100)
        let running = Self.record(localID: "b", stage: .running, updatedAt: 100)
        #expect(waiting.requiresAttention)
        #expect(!running.requiresAttention)
    }

    // MARK: - Deterministic ordering

    @Test
    func attentionRecordsSortAheadOfRunning() {
        let running = Self.record(localID: "a", stage: .running, updatedAt: 500)
        let waiting = Self.record(localID: "b", stage: .awaitingChoice, updatedAt: 100)
        // `running` is newer, but `waiting` needs attention and must lead.
        let ordered = [running, waiting].attentionOrdered()
        #expect(ordered.map(\.id.agentLocalID) == ["b", "a"])
    }

    @Test
    func withinAGroupNewerSortsFirst() {
        let older = Self.record(localID: "a", stage: .running, updatedAt: 100)
        let newer = Self.record(localID: "b", stage: .running, updatedAt: 200)
        let ordered = [older, newer].attentionOrdered()
        #expect(ordered.map(\.id.agentLocalID) == ["b", "a"])
    }

    @Test
    func equalTimestampsBreakTieOnIdentityForTotalOrder() {
        // Identical stage + timestamp: the identity-string tie-break makes
        // the order total and stable regardless of input order.
        let z = Self.record(localID: "zzz", stage: .running, updatedAt: 300)
        let a = Self.record(localID: "aaa", stage: .running, updatedAt: 300)
        #expect([z, a].attentionOrdered().map(\.id.agentLocalID) == ["aaa", "zzz"])
        #expect([a, z].attentionOrdered().map(\.id.agentLocalID) == ["aaa", "zzz"])
    }

    @Test
    func fullOrderingAcrossBothGroups() {
        // Two attention records and two non-attention records, deliberately
        // shuffled. Expected: attention group (newest-first) then the rest
        // (newest-first).
        let approval = Self.record(localID: "approval", stage: .awaitingApproval, updatedAt: 100)
        let choice = Self.record(localID: "choice", stage: .awaitingChoice, updatedAt: 400)
        let running = Self.record(localID: "running", stage: .running, updatedAt: 300)
        let completed = Self.record(localID: "completed", stage: .completed, updatedAt: 900)

        let ordered = [running, approval, completed, choice].attentionOrdered()
        #expect(ordered.map(\.id.agentLocalID) == ["choice", "approval", "completed", "running"])
    }

    @Test
    func ledgerProjectionsAreConsistent() {
        var ledger = SessionLedger()
        let waiting = Self.record(localID: "w", stage: .awaitingApproval, updatedAt: 100)
        let liveNew = Self.record(localID: "n", stage: .running, updatedAt: 500)
        let liveOld = Self.record(localID: "o", stage: .running, updatedAt: 200)
        // Seed via the reducer so we never reach around the mutation surface.
        ledger = Self.seed([waiting, liveNew, liveOld], into: ledger)

        #expect(ledger.orderedRecords.map(\.id.agentLocalID) == ["w", "n", "o"])
        #expect(ledger.attentionRecords.map(\.id.agentLocalID) == ["w"])
        // attentionRecords is exactly the requiresAttention prefix of
        // orderedRecords.
        #expect(ledger.attentionRecords == ledger.orderedRecords.filter(\.requiresAttention))
    }

    @Test
    func orderingIsDeterministicAcrossRepeatedProjections() {
        var ledger = SessionLedger()
        var records: [SessionRecord] = []
        for i in 0..<6 {
            let local = "s\(i)"
            let stage: SessionStage = (i % 2 == 0) ? .running : .awaitingChoice
            let ts = TimeInterval((i * 37) % 5)  // forces timestamp ties
            records.append(Self.record(localID: local, stage: stage, updatedAt: ts))
        }
        ledger = Self.seed(records, into: ledger)
        let first = ledger.orderedRecords.map(\.id.stringValue)
        let second = ledger.orderedRecords.map(\.id.stringValue)
        #expect(first == second)
    }

    // MARK: - Fixtures

    private static func record(
        localID: String,
        stage: SessionStage,
        updatedAt seconds: TimeInterval
    ) -> SessionRecord {
        let id = SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: localID)
        let ts = Date(timeIntervalSince1970: seconds)
        return SessionRecord(
            id: id,
            stage: stage,
            title: localID,
            summary: "",
            firstSeenAt: ts,
            updatedAt: ts,
            pendingApproval: stage == .awaitingApproval
                ? ApprovalPrompt(title: "t", summary: "s", primaryLabel: "Allow", secondaryLabel: "Deny")
                : nil,
            pendingApprovalID: stage == .awaitingApproval ? "ap-\(localID)" : nil,
            pendingChoice: stage == .awaitingChoice
                ? ChoicePrompt(title: "t", summary: "s", options: ["a", "b"])
                : nil,
            pendingChoiceID: stage == .awaitingChoice ? "ch-\(localID)" : nil
        )
    }

    /// Seeds a ledger purely through the reducer: a `session_started`
    /// brings each record into existence, then a stage-setting event drives
    /// it to the desired stage. This keeps the test honest about the
    /// "single mutation surface" rule (§5.5) — projections are only ever
    /// read, never used to install state.
    private static func seed(
        _ records: [SessionRecord],
        into ledger: SessionLedger
    ) -> SessionLedger {
        var ledger = ledger
        for record in records {
            ledger.apply(
                .sessionStarted(
                    SessionStartedPayload(
                        sessionID: record.id,
                        agent: record.id.agent,
                        title: record.title,
                        summary: record.summary,
                        initialStage: .running
                    )
                ),
                at: record.updatedAt
            )
            switch record.stage {
            case .running:
                break
            case .awaitingApproval:
                ledger.apply(
                    .approvalRequested(
                        ApprovalRequestPayload(
                            sessionID: record.id,
                            approvalID: record.pendingApprovalID ?? "ap",
                            prompt: record.pendingApproval
                                ?? ApprovalPrompt(title: "t", summary: "s", primaryLabel: "Allow", secondaryLabel: "Deny")
                        )
                    ),
                    at: record.updatedAt
                )
            case .awaitingChoice:
                ledger.apply(
                    .choiceRequested(
                        ChoiceRequestPayload(
                            sessionID: record.id,
                            choiceID: record.pendingChoiceID ?? "ch",
                            prompt: record.pendingChoice
                                ?? ChoicePrompt(title: "t", summary: "s", options: ["a", "b"])
                        )
                    ),
                    at: record.updatedAt
                )
            case .completed:
                // Use a turn boundary, not a whole-session end: `.session`
                // evicts the record (§5.4), which would leave nothing to
                // project. `.turn` leaves a present `completed` row.
                ledger.apply(
                    .sessionCompleted(
                        SessionCompletedPayload(
                            sessionID: record.id,
                            summary: record.summary,
                            kind: .turn
                        )
                    ),
                    at: record.updatedAt
                )
            }
        }
        return ledger
    }
}
