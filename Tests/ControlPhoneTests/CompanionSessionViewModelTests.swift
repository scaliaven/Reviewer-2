import Foundation
import Testing
@testable import ControlPhone
@testable import ControlCore

/// Tests for the Companion (iPhone) projection foundation:
/// `CompanionSessionViewModel` and `ApprovalCardModel`.
///
/// These assert the two contracts the view model must honour:
///   1. It is a *pure projection* of a `SessionLedger` — ordered list,
///      attention sublist, lookup — never a mutation surface
///      (docs/design/protocol.md §2.4 / §5.5).
///   2. User decisions are emitted only as `ControlEvent.approvalResolved`
///      / `.choiceResolved` values for a transport to seal; building one
///      does not advance the local ledger (§5.5: "no second mutation
///      surface").
@Suite("CompanionSessionViewModel")
struct CompanionSessionViewModelTests {

    // MARK: - Fixtures

    static func id(_ local: String) -> SessionIdentity {
        SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: local)
    }

    /// Builds a ledger purely through the reducer (the single mutation
    /// surface). Returns the ledger; the view model only ever reads it.
    static func ledgerWith(
        running: [(String, TimeInterval)] = [],
        awaitingApproval: [(String, TimeInterval)] = [],
        awaitingChoice: [(String, TimeInterval)] = []
    ) -> SessionLedger {
        var ledger = SessionLedger()
        func start(_ local: String, _ t: TimeInterval) {
            ledger.apply(
                .sessionStarted(
                    SessionStartedPayload(
                        sessionID: id(local), agent: .claudeCode,
                        title: local, summary: "", initialStage: .running
                    )
                ),
                at: Date(timeIntervalSince1970: t)
            )
        }
        for (local, t) in running { start(local, t) }
        for (local, t) in awaitingApproval {
            start(local, t)
            ledger.apply(
                .approvalRequested(
                    ApprovalRequestPayload(
                        sessionID: id(local),
                        approvalID: "ap-\(local)",
                        prompt: ApprovalPrompt(
                            title: "Run shell command",
                            summary: "wants to run `rm -rf build/`",
                            affectedPath: "build/",
                            primaryLabel: "Allow once",
                            secondaryLabel: "Deny",
                            suggestions: ["never delete build/"]
                        )
                    )
                ),
                at: Date(timeIntervalSince1970: t)
            )
        }
        for (local, t) in awaitingChoice {
            start(local, t)
            ledger.apply(
                .choiceRequested(
                    ChoiceRequestPayload(
                        sessionID: id(local),
                        choiceID: "ch-\(local)",
                        prompt: ChoicePrompt(
                            title: "Pick a base",
                            summary: "which branch?",
                            options: ["main", "develop"]
                        )
                    )
                ),
                at: Date(timeIntervalSince1970: t)
            )
        }
        return ledger
    }

    // MARK: - Projection: ordering / attention filter

    @Test
    func projectsOrderedAndAttentionSublists() {
        let ledger = Self.ledgerWith(
            running: [("run-old", 100), ("run-new", 900)],
            awaitingApproval: [("appr", 200)],
            awaitingChoice: [("choice", 300)]
        )
        let vm = CompanionSessionViewModel(ledger: ledger)

        // Attention items lead (choice@300 then appr@200), then running
        // newest-first (run-new@900 then run-old@100).
        #expect(vm.orderedSessions.map(\.id.agentLocalID) == ["choice", "appr", "run-new", "run-old"])
        #expect(vm.attentionSessions.map(\.id.agentLocalID) == ["choice", "appr"])
        #expect(vm.hasAttentionItems)
        // attentionSessions is exactly the requiresAttention prefix.
        #expect(vm.attentionSessions == vm.orderedSessions.filter(\.requiresAttention))
    }

    @Test
    func noAttentionItemsWhenAllRunning() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(running: [("a", 1)]))
        #expect(!vm.hasAttentionItems)
        #expect(vm.attentionSessions.isEmpty)
    }

    @Test
    func lookupByIdentity() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(running: [("a", 1)]))
        #expect(vm.session(Self.id("a"))?.id.agentLocalID == "a")
        #expect(vm.session(Self.id("missing")) == nil)
    }

    @Test
    func adoptReplacesSnapshotWithoutLocalMutation() {
        var vm = CompanionSessionViewModel()
        #expect(vm.orderedSessions.isEmpty)
        vm.adopt(Self.ledgerWith(running: [("a", 1)]))
        #expect(vm.orderedSessions.map(\.id.agentLocalID) == ["a"])
    }

    // MARK: - ApprovalCardModel projection

    @Test
    func approvalCardDerivedFromPendingApproval() {
        let ledger = Self.ledgerWith(awaitingApproval: [("appr", 200)])
        let vm = CompanionSessionViewModel(ledger: ledger)
        let card = vm.approvalCard(for: Self.id("appr"))
        #expect(card != nil)
        #expect(card?.approvalID == "ap-appr")
        #expect(card?.id == "ap-appr")
        #expect(card?.affectedPath == "build/")
        #expect(card?.primaryLabel == "Allow once")
        #expect(card?.secondaryLabel == "Deny")
        #expect(card?.suggestions == ["never delete build/"])
        #expect(card?.sessionID == Self.id("appr"))
    }

    @Test
    func approvalCardIsNilWithoutPendingApproval() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(running: [("a", 1)]))
        #expect(vm.approvalCard(for: Self.id("a")) == nil)
        #expect(ApprovalCardModel(record: vm.session(Self.id("a"))!) == nil)
    }

    // MARK: - Decisions emit events only (no second mutation surface)

    @Test
    func approvalDecisionEmitsApprovalResolvedEvent() {
        let ledger = Self.ledgerWith(awaitingApproval: [("appr", 200)])
        let vm = CompanionSessionViewModel(ledger: ledger)

        let event = vm.approvalDecision(for: Self.id("appr"), outcome: .allowOnce, summary: "ok")
        guard case .approvalResolved(let payload)? = event else {
            Issue.record("expected .approvalResolved"); return
        }
        #expect(payload.sessionID == Self.id("appr"))
        #expect(payload.approvalID == "ap-appr")  // bound to the in-flight approval
        #expect(payload.outcome == .allowOnce)
        #expect(payload.summary == "ok")

        // Crucial: producing the event did NOT advance the local ledger.
        // The session is still awaiting approval until the resolved event
        // round-trips through the reducer on the authoritative side.
        #expect(vm.session(Self.id("appr"))?.stage == .awaitingApproval)
        #expect(vm.ledger == ledger)
    }

    @Test
    func approvalDecisionIsNilWhenNoApprovalPending() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(running: [("a", 1)]))
        #expect(vm.approvalDecision(for: Self.id("a"), outcome: .deny) == nil)
        #expect(vm.approvalDecision(for: Self.id("missing"), outcome: .deny) == nil)
    }

    @Test
    func choiceDecisionEmitsChoiceResolvedEvent() {
        let ledger = Self.ledgerWith(awaitingChoice: [("choice", 300)])
        let vm = CompanionSessionViewModel(ledger: ledger)

        let event = vm.choiceDecision(for: Self.id("choice"), optionIndex: 1, summary: "develop")
        guard case .choiceResolved(let payload)? = event else {
            Issue.record("expected .choiceResolved"); return
        }
        #expect(payload.choiceID == "ch-choice")
        #expect(payload.selection == .selected(1))
        #expect(payload.summary == "develop")
        // No local mutation.
        #expect(vm.session(Self.id("choice"))?.stage == .awaitingChoice)
        #expect(vm.ledger == ledger)
    }

    @Test
    func choiceDecisionRejectsOutOfRangeOptionIndex() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(awaitingChoice: [("choice", 300)]))
        // options = ["main","develop"]; index 2 is out of range ⇒ no event.
        #expect(vm.choiceDecision(for: Self.id("choice"), optionIndex: 2) == nil)
        #expect(vm.choiceDecision(for: Self.id("choice"), optionIndex: -1) == nil)
    }

    @Test
    func choiceResolvedElsewhereEmitsEvent() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(awaitingChoice: [("choice", 300)]))
        let event = vm.choiceResolvedElsewhere(for: Self.id("choice"))
        guard case .choiceResolved(let payload)? = event else {
            Issue.record("expected .choiceResolved"); return
        }
        #expect(payload.selection == .resolvedElsewhere)
    }

    @Test
    func choiceDecisionIsNilWhenNoChoicePending() {
        let vm = CompanionSessionViewModel(ledger: Self.ledgerWith(running: [("a", 1)]))
        #expect(vm.choiceDecision(for: Self.id("a"), optionIndex: 0) == nil)
        #expect(vm.choiceResolvedElsewhere(for: Self.id("a")) == nil)
    }

    /// End-to-end: the emitted event, when actually fed through the reducer
    /// (the single mutation surface) on the authoritative side, resolves
    /// the prompt. This proves the view model emits a *correct* event
    /// without itself being that mutation surface.
    @Test
    func emittedEventResolvesWhenFedThroughReducer() {
        let ledger = Self.ledgerWith(awaitingApproval: [("appr", 200)])
        let vm = CompanionSessionViewModel(ledger: ledger)
        guard let event = vm.approvalDecision(for: Self.id("appr"), outcome: .allowOnce) else {
            Issue.record("expected an event"); return
        }
        let advanced = ledger.applying(event, at: Date(timeIntervalSince1970: 500))
        #expect(advanced.records[Self.id("appr")]?.stage == .running)
        #expect(advanced.records[Self.id("appr")]?.pendingApprovalID == nil)
    }
}
