import Foundation
import Testing
import CryptoKit
@testable import ControlPhone
@testable import ControlCore

/// End-to-end tests for the Companion-side glue the iPhone app drives:
/// `DemoPairing` (real crypto, no relay), `LoopbackHost` (the scripted Mac
/// stand-in), `DemoScenario`, and the `CompanionSessionViewModel → FrameLink`
/// decision path. These prove the full approve/deny round-trip a user sees in
/// the simulator, headlessly on macOS.
@Suite("Companion loopback (approve/deny round-trip)")
struct CompanionLoopbackTests {

    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - DemoPairing derives one shared key on both ends

    @Test
    func demoPairingBothSidesShareOneKey() {
        let pair = DemoPairing.make(pairingID: "demo-fixed")
        #expect(pair.host.pairingID == "demo-fixed")
        #expect(pair.companion.pairingID == "demo-fixed")
        #expect(pair.host.side == .host)
        #expect(pair.companion.side == .companion)
        // Same derived key bytes on both ends.
        let h = pair.host.kPair.withUnsafeBytes { Data($0) }
        let c = pair.companion.kPair.withUnsafeBytes { Data($0) }
        #expect(h == c)
        // Identical 6-word fingerprint (the out-of-band compare value).
        #expect(pair.host.fingerprintWords == pair.companion.fingerprintWords)
        #expect(pair.host.fingerprintWords.count == 6)
    }

    // MARK: - Seeding the mirror from the scripted host

    /// Wires a companion `FrameLink` to a `LoopbackHost` and replays the demo
    /// script into the companion mirror, returning both ends ready to drive.
    static func seededLink() throws -> (companion: FrameLink, host: LoopbackHost) {
        let pair = DemoPairing.make()
        var companion = FrameLink(pairing: pair.companion)
        var host = LoopbackHost(pairing: pair.host)
        for (event, at) in DemoScenario.script(now: t0) {
            let frame = try host.emit(event, at: at)
            _ = try companion.ingest(frame)
        }
        return (companion, host)
    }

    @Test
    func demoScriptPopulatesAttentionList() throws {
        let (companion, _) = try Self.seededLink()
        let vm = CompanionSessionViewModel(ledger: companion.ledger)

        // Three sessions; three need attention (two approvals, one choice).
        #expect(vm.orderedSessions.count == 3)
        #expect(vm.attentionSessions.count == 3)
        #expect(vm.hasAttentionItems)

        let refactor = DemoScenario.sessionID("refactor-auth")
        let card = vm.approvalCard(for: refactor)
        #expect(card != nil)
        #expect(card?.affectedPath == ".build/")
        #expect(card?.approvalID == "ap-refactor-1")
        // The card carries the full expandable detail body (the command
        // preview), not just the one-line summary — see ApprovalCardModel.body.
        #expect(card?.body?.isEmpty == false)
    }

    // MARK: - The approve path: tap → seal → host → echo → mirror clears

    @Test
    func approveOnceClearsTheCardAfterHostEcho() throws {
        var (companion, host) = try Self.seededLink()
        let refactor = DemoScenario.sessionID("refactor-auth")

        // The view model mints the decision from the *current mirror*.
        let vm = CompanionSessionViewModel(ledger: companion.ledger)
        let decision = vm.approvalDecision(for: refactor, outcome: .allowOnce)
        #expect(decision != nil)

        // Seal it as a Companion→Host frame and hand it to the loopback host.
        let frame = try companion.seal(decision!, at: Self.t0, envelopeID: "d1")
        let replies = try host.receive(frame, at: Self.t0.addingTimeInterval(1))
        #expect(replies.count == 1)             // the host echoes the resolution

        // The companion mirror only clears once it ingests the host's echo.
        #expect(companion.ledger.records[refactor]?.pendingApprovalID == "ap-refactor-1")
        for reply in replies { _ = try companion.ingest(reply) }

        let cleared = companion.ledger.records[refactor]
        #expect(cleared?.pendingApprovalID == nil)
        #expect(cleared?.stage == .running)
        // Two attention items remain (the second approval + the choice).
        #expect(CompanionSessionViewModel(ledger: companion.ledger).attentionSessions.count == 2)
    }

    // MARK: - Every approval outcome clears the card (Bug A guard)

    /// Allow-once, allow-always, and deny must each clear the pending approval
    /// and return the session to `running` once the host echoes the
    /// resolution. The reducer does not branch on outcome — this pins that so
    /// a future change can't make one button silently no-op.
    @Test(arguments: [ApprovalOutcome.allowOnce, .allowAlways, .deny])
    func everyApprovalOutcomeClearsTheCard(_ outcome: ApprovalOutcome) throws {
        var (companion, host) = try Self.seededLink()
        let refactor = DemoScenario.sessionID("refactor-auth")

        let decision = CompanionSessionViewModel(ledger: companion.ledger)
            .approvalDecision(for: refactor, outcome: outcome)
        #expect(decision != nil)

        let frame = try companion.seal(decision!, at: Self.t0, envelopeID: "d1")
        for reply in try host.receive(frame, at: Self.t0) { _ = try companion.ingest(reply) }

        let cleared = companion.ledger.records[refactor]
        #expect(cleared?.pendingApprovalID == nil)
        #expect(cleared?.stage == .running)
    }

    /// Resolving every attention item in sequence drains the "needs you" list
    /// to empty — proving the companion→host seq counter advances cleanly
    /// across back-to-back decisions (no second resolution dropped).
    @Test
    func resolvingEveryAttentionItemInSequenceDrainsTheList() throws {
        var (companion, host) = try Self.seededLink()
        let refactor = DemoScenario.sessionID("refactor-auth")
        let tests = DemoScenario.sessionID("write-tests")
        let deploy = DemoScenario.sessionID("deploy-staging")

        func resolveApproval(_ id: SessionIdentity, _ outcome: ApprovalOutcome, _ eid: String) throws {
            let d = CompanionSessionViewModel(ledger: companion.ledger)
                .approvalDecision(for: id, outcome: outcome)!
            let f = try companion.seal(d, at: Self.t0, envelopeID: eid)
            for r in try host.receive(f, at: Self.t0) { _ = try companion.ingest(r) }
        }

        try resolveApproval(refactor, .allowOnce, "d1")
        try resolveApproval(tests, .allowAlways, "d2")

        let choice = CompanionSessionViewModel(ledger: companion.ledger)
            .choiceDecision(for: deploy, optionIndex: 0)!
        let cf = try companion.seal(choice, at: Self.t0, envelopeID: "d3")
        for r in try host.receive(cf, at: Self.t0) { _ = try companion.ingest(r) }

        #expect(CompanionSessionViewModel(ledger: companion.ledger).attentionSessions.isEmpty)
    }

    // MARK: - The choice path

    @Test
    func choosingAnOptionClearsTheChoiceAfterHostEcho() throws {
        var (companion, host) = try Self.seededLink()
        let deploy = DemoScenario.sessionID("deploy-staging")

        let vm = CompanionSessionViewModel(ledger: companion.ledger)
        let decision = vm.choiceDecision(for: deploy, optionIndex: 0)  // "staging"
        #expect(decision != nil)

        let frame = try companion.seal(decision!, at: Self.t0, envelopeID: "c1")
        let replies = try host.receive(frame, at: Self.t0.addingTimeInterval(1))
        for reply in replies { _ = try companion.ingest(reply) }

        let cleared = companion.ledger.records[deploy]
        #expect(cleared?.pendingChoiceID == nil)
        #expect(cleared?.stage == .running)
    }

    // MARK: - A stale tap after the prompt cleared produces no frame

    @Test
    func decisionOnAClearedPromptMintsNothing() throws {
        var (companion, host) = try Self.seededLink()
        let refactor = DemoScenario.sessionID("refactor-auth")

        // First decision clears the approval.
        let first = CompanionSessionViewModel(ledger: companion.ledger)
            .approvalDecision(for: refactor, outcome: .deny)!
        let frame = try companion.seal(first, at: Self.t0, envelopeID: "d1")
        for reply in try host.receive(frame, at: Self.t0) { _ = try companion.ingest(reply) }

        // A second tap on the now-cleared card mints nothing.
        let stale = CompanionSessionViewModel(ledger: companion.ledger)
            .approvalDecision(for: refactor, outcome: .allowOnce)
        #expect(stale == nil)
    }
}
