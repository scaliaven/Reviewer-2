import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Round-trip tests for `FrameLink` — the seal/ingest engine that ties the
/// reducer, the AEAD codec, and the envelope codec together.
///
/// These drive a full **Host ↔ Companion** loop entirely in-process (no
/// sockets): a Host end and a Companion end share one `K_pair`, the Host
/// replicates session state down, the Companion seals a decision back, and
/// the Host's mirror advances — the headless proof of the iPhone approve/deny
/// path (docs/design/pairing.md §5.4 / §5.8, protocol.md §5.5).
@Suite("FrameLink round-trip")
struct FrameLinkTests {

    // MARK: - Shared pairing material

    static let kPair = SymmetricKey(data: Data((0..<32).map { UInt8(($0 * 9 + 1) & 0xff) }))
    static let pairingID = "pair-frame-link-0001"
    static let roomID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    /// One side of the shared Pairing. Host and Companion derive the same
    /// `K_pair`; only `side` (and thus the seal/open directions) differ.
    static func pairing(_ side: PairingSide) -> EstablishedPairing {
        EstablishedPairing(
            pairingID: pairingID,
            roomID: roomID,
            kPair: kPair,
            fingerprint: Data([0x09, 0x5b, 0x90, 0xeb, 0x6b, 0x86]),
            fingerprintWords: ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"],
            token: "tok-\(side.rawValue)",
            side: side
        )
    }

    static func sid(_ local: String) -> SessionIdentity {
        SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: local)
    }

    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func started(_ id: SessionIdentity) -> ControlEvent {
        .sessionStarted(SessionStartedPayload(
            sessionID: id, agent: .claudeCode, title: "build agent",
            summary: "", initialStage: .running))
    }

    static func approvalRequested(_ id: SessionIdentity, _ approvalID: String) -> ControlEvent {
        .approvalRequested(ApprovalRequestPayload(
            sessionID: id, approvalID: approvalID,
            prompt: ApprovalPrompt(
                title: "Run shell command",
                summary: "wants to run `rm -rf build/`",
                affectedPath: "build/",
                primaryLabel: "Allow once", secondaryLabel: "Deny")))
    }

    // MARK: - Host → Companion replication

    @Test
    func hostReplicatesApprovalRequestIntoCompanionMirror() throws {
        var host = FrameLink(pairing: Self.pairing(.host))
        var companion = FrameLink(pairing: Self.pairing(.companion))
        let id = Self.sid("S1")

        let started = Self.started(id)
        let requested = Self.approvalRequested(id, "ap-1")
        let f1 = try host.seal(started, at: Self.t0, envelopeID: "e1")
        let f2 = try host.seal(requested, at: Self.t0.addingTimeInterval(1), envelopeID: "e2")

        #expect(try companion.ingest(f1) == .applied(started))
        #expect(try companion.ingest(f2) == .applied(requested))

        let record = companion.ledger.records[id]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingApprovalID == "ap-1")
        #expect(record?.pendingApproval?.affectedPath == "build/")
    }

    // MARK: - Companion decision → Host (the approve path)

    @Test
    func companionApprovalDecisionAdvancesHostMirror() throws {
        // Host already knows about a session awaiting approval.
        var hostLedger = SessionLedger()
        let id = Self.sid("S1")
        hostLedger.apply(Self.started(id), at: Self.t0)
        hostLedger.apply(Self.approvalRequested(id, "ap-1"), at: Self.t0.addingTimeInterval(1))
        var host = FrameLink(pairing: Self.pairing(.host), ledger: hostLedger)
        var companion = FrameLink(pairing: Self.pairing(.companion))

        // Companion seals the user's "Allow once" decision.
        let decision = ControlEvent.approvalResolved(ApprovalResolvedPayload(
            sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
        let frame = try companion.seal(decision, at: Self.t0.addingTimeInterval(2), envelopeID: "d1")

        // The decision frame is Companion→Host (0x21); the Host opens it.
        let header = try FrameCodec.readHeader(frame)
        #expect(header.eventClass == ControlEventClass.userDecision)

        #expect(try host.ingest(frame) == .applied(decision))
        let record = host.ledger.records[id]
        #expect(record?.pendingApprovalID == nil)
        #expect(record?.stage == .running)
    }

    @Test
    func denyOutcomeAlsoClearsPendingApproval() throws {
        var hostLedger = SessionLedger()
        let id = Self.sid("S1")
        hostLedger.apply(Self.started(id), at: Self.t0)
        hostLedger.apply(Self.approvalRequested(id, "ap-1"), at: Self.t0.addingTimeInterval(1))
        var host = FrameLink(pairing: Self.pairing(.host), ledger: hostLedger)
        var companion = FrameLink(pairing: Self.pairing(.companion))

        let deny = ControlEvent.approvalResolved(ApprovalResolvedPayload(
            sessionID: id, approvalID: "ap-1", outcome: .deny, summary: "denied from phone"))
        let frame = try companion.seal(deny, at: Self.t0.addingTimeInterval(2), envelopeID: "d1")
        #expect(try host.ingest(frame) == .applied(deny))

        let record = host.ledger.records[id]
        #expect(record?.pendingApproval == nil)
        #expect(record?.stage == .running)
        #expect(record?.summary == "denied from phone")
    }

    // MARK: - Sequence numbers

    @Test
    func outboundSeqIsMonotonicFromZero() throws {
        var host = FrameLink(pairing: Self.pairing(.host))
        let id = Self.sid("S1")
        let a = try host.seal(Self.started(id), at: Self.t0, envelopeID: "e1")
        let b = try host.seal(Self.started(id), at: Self.t0, envelopeID: "e2")
        #expect(try FrameCodec.readHeader(a).seq == 0)
        #expect(try FrameCodec.readHeader(b).seq == 1)
        #expect(host.nextOutboundSeq == 2)
    }

    // MARK: - Replay / tamper / direction rejection

    @Test
    func replayedFrameIsDroppedNotReapplied() throws {
        var host = FrameLink(pairing: Self.pairing(.host))
        var companion = FrameLink(pairing: Self.pairing(.companion))
        let id = Self.sid("S1")
        let f = try host.seal(Self.started(id), at: Self.t0, envelopeID: "e1")

        #expect(try companion.ingest(f) == .applied(Self.started(id)))
        // Re-feeding the identical frame (same seq) is a replay.
        #expect(try companion.ingest(f) == .duplicate)
        #expect(companion.lastInboundSeq == 0)
    }

    @Test
    func tamperedCiphertextIsRejectedWithNoPlaintext() throws {
        var host = FrameLink(pairing: Self.pairing(.host))
        var companion = FrameLink(pairing: Self.pairing(.companion))
        let id = Self.sid("S1")
        var frame = try host.seal(Self.started(id), at: Self.t0, envelopeID: "e1")
        // Flip a byte in the ciphertext region (past the 21-byte header).
        frame[frame.index(frame.startIndex, offsetBy: FrameCodec.headerByteCount)] ^= 0xFF

        #expect(throws: FrameLink.LinkError.authenticationFailed) {
            try companion.ingest(frame)
        }
        #expect(companion.ledger.records.isEmpty)
    }

    @Test
    func aDeviceCannotOpenItsOwnDirectionFrame() throws {
        // A Companion seals Companion→Host. Feeding that frame back into a
        // Companion end (which expects Host→Companion) must fail the tag.
        var companionA = FrameLink(pairing: Self.pairing(.companion))
        var companionB = FrameLink(pairing: Self.pairing(.companion))
        let id = Self.sid("S1")
        let decision = ControlEvent.approvalResolved(ApprovalResolvedPayload(
            sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
        let frame = try companionA.seal(decision, at: Self.t0, envelopeID: "d1")

        #expect(throws: FrameLink.LinkError.authenticationFailed) {
            try companionB.ingest(frame)
        }
    }

    @Test
    func malformedPlaintextIsRejected() throws {
        // Seal non-JSON bytes directly under the Host→Companion direction,
        // then ingest as a Companion: it opens, but the envelope decode fails.
        let companionPairing = Self.pairing(.companion)
        var companion = FrameLink(pairing: companionPairing)
        let junk = try FrameCodec.seal(
            plaintext: Data("not an envelope".utf8),
            key: Self.kPair,
            pairingID: Self.pairingID,
            seq: 0,
            direction: .hostToCompanion,
            eventClass: ControlEventClass.sessionUpdate)

        #expect(throws: FrameLink.LinkError.malformedEnvelope) {
            try companion.ingest(junk)
        }
    }
}
