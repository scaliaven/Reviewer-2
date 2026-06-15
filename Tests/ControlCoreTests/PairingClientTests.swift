import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Tests for the six-digit pairing handshake client
/// (`Sources/ControlCore/Pairing/PairingClient.swift`).
///
/// The injected `PairingHTTP` is a scripted mock returning the documented
/// relay JSON shapes (relay/src/pairRoom.ts + the handshake-route contract),
/// so the full Host and Companion roles run with NO networking. We assert:
///   - both roles drive to an established pairing,
///   - both sides derive the IDENTICAL K_pair + fingerprint (pairing.md §5.2),
///   - the `fp_hash` POSTed to /pair/confirm is 64 lowercase hex,
///   - typed relay failures surface as typed `PairingError.relay(...)`,
///   - poll/confirm retry loops advance and terminate.
@Suite("Pairing handshake client")
struct PairingClientTests {

    // A no-op sleep so retry loops run instantly under test.
    static let instantSleep: @Sendable (Duration) async throws -> Void = { _ in }

    // MARK: - Scripted mock transport

    /// A mock `PairingHTTP` driven by a queue of canned responses, recording
    /// every request it received. Each role-test scripts the exact relay
    /// answers in order.
    actor MockHTTP: PairingHTTP {
        private var scripted: [PairingResponse]
        private(set) var requests: [PairingRequest] = []

        init(_ scripted: [PairingResponse]) {
            self.scripted = scripted
        }

        func send(_ request: PairingRequest) async throws -> PairingResponse {
            requests.append(request)
            guard !scripted.isEmpty else {
                // Defensive: a role asked for more round-trips than scripted.
                return .failure(.other("script_exhausted"))
            }
            return scripted.removeFirst()
        }

        func recordedRequests() -> [PairingRequest] { requests }
    }

    // MARK: - Fixed key material so vectors are reproducible

    static let hostSecretBytes = Data((0..<32).map { UInt8(($0 * 7 + 3) & 0xff) })
    static let companionSecretBytes = Data((0..<32).map { UInt8(($0 * 5 + 11) & 0xff) })
    static let roomUUID = UUID(uuidString: "A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF")!

    static func hostSecret() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostSecretBytes)
    }
    static func companionSecret() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: companionSecretBytes)
    }

    /// A tiny `Sendable` box so the `onInvitation` closure can publish into
    /// the test without a captured-`var` data race.
    final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ initial: Value) { stored = initial }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    // MARK: - Companion role: claim -> confirm -> established

    @Test
    func companionRoleDrivesToEstablished() async throws {
        let host = try Self.hostSecret()
        let hostPubB64 = host.publicKey.rawRepresentation.base64EncodedString()

        // Relay: claim returns the host pubkey; confirm is pending once,
        // then returns tokens.
        let mock = MockHTTP([
            .claimed(roomID: Self.roomUUID.uuidString, hostPublicKey: hostPubB64),
            .awaitingPeer,
            .confirmed(pairingID: "11111111-2222-3333-4444-555555555555", token: "companion-token"),
        ])
        let client = PairingClient(http: mock)

        let established = try await client.runCompanion(
            pairingCode: "428913",
            sleep: Self.instantSleep
        )

        #expect(established.side == .companion)
        #expect(established.pairingID == "11111111-2222-3333-4444-555555555555")
        #expect(established.token == "companion-token")
        #expect(established.roomID == Self.roomUUID)
        #expect(established.fingerprintWords.count == 6)
        #expect(established.fingerprint.count == 6)
        #expect(established.sealDirection == .companionToHost)
        #expect(established.openDirection == .hostToCompanion)

        // The claim carried the typed six digits and a base64 companion key.
        let reqs = await mock.recordedRequests()
        #expect(reqs.count == 3)
        if case let .claim(code, companionPub) = reqs[0] {
            #expect(code == "428913")
            #expect(Data(base64Encoded: companionPub)?.count == 32)
        } else {
            Issue.record("first request was not a claim")
        }
        // Both confirm requests carry side=companion and a 64-hex fp_hash.
        for r in reqs[1...] {
            if case let .confirm(_, side, fpHash) = r {
                #expect(side == .companion)
                #expect(fpHash.count == 64)
                #expect(fpHash.allSatisfy { $0.isHexDigit && !$0.isUppercase })
            } else {
                Issue.record("expected confirm request")
            }
        }
    }

    // MARK: - Host role: open -> poll(awaiting) -> poll(joined) -> confirm

    @Test
    func hostRoleDrivesToEstablished() async throws {
        let companion = try Self.companionSecret()
        let companionPubB64 = companion.publicKey.rawRepresentation.base64EncodedString()

        let invitation = Box<PairingClient.HostInvitation?>(nil)

        let mock = MockHTTP([
            .opened(
                roomID: Self.roomUUID.uuidString,
                pairingCode: "428913",
                expiresAt: "2026-06-01T00:05:00Z",
                hostPollToken: "host-poll-token"
            ),
            .awaitingClaim,                                   // first poll: not yet
            .companionJoined(companionPublicKey: companionPubB64),  // second poll: joined
            .confirmed(pairingID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", token: "host-token"),
        ])
        let client = PairingClient(http: mock)

        let established = try await client.runHost(
            onInvitation: { invitation.value = $0 },
            sleep: Self.instantSleep
        )

        #expect(established.side == .host)
        #expect(established.pairingID == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        #expect(established.token == "host-token")
        #expect(established.sealDirection == .hostToCompanion)
        #expect(established.openDirection == .companionToHost)

        // The invitation surfaced the six digits before polling.
        #expect(invitation.value?.pairingCode == "428913")
        #expect(invitation.value?.roomID == Self.roomUUID)

        let reqs = await mock.recordedRequests()
        // open, poll, poll, confirm = 4 requests.
        #expect(reqs.count == 4)
        if case let .open(hostPub) = reqs[0] {
            #expect(Data(base64Encoded: hostPub)?.count == 32)
        } else {
            Issue.record("first request was not open")
        }
        if case let .poll(roomID, token) = reqs[1] {
            #expect(roomID == Self.roomUUID.uuidString)
            #expect(token == "host-poll-token")
        } else {
            Issue.record("second request was not poll")
        }
    }

    // MARK: - End-to-end: Host and Companion derive the SAME key/fingerprint

    @Test
    func hostAndCompanionDeriveIdenticalKeyAndFingerprint() async throws {
        // We cannot run both roles in one PairingClient (each mints its own
        // ephemeral key). Instead we drive both roles with mocks whose
        // scripted pubkeys are a MATCHED pair: companion's claim returns a
        // fixed host pubkey, host's poll returns a fixed companion pubkey,
        // and we cross-check the resulting fingerprints against an
        // independent derivation.
        //
        // To get a genuine match we let each client mint its own ephemeral
        // key, capture the public key it sent, and feed it to the peer.

        // 1. Run the companion against a mock; capture the companion pubkey
        //    it published in its claim, and inject a fixed host pubkey.
        let host = try Self.hostSecret()
        let hostPubB64 = host.publicKey.rawRepresentation.base64EncodedString()
        let companionMock = MockHTTP([
            .claimed(roomID: Self.roomUUID.uuidString, hostPublicKey: hostPubB64),
            .confirmed(pairingID: "pid", token: "ct"),
        ])
        let companionClient = PairingClient(http: companionMock)
        let companionEstablished = try await companionClient.runCompanion(
            pairingCode: "000000",
            sleep: Self.instantSleep
        )
        // Extract the companion's published ephemeral pubkey from its claim.
        let companionReqs = await companionMock.recordedRequests()
        guard case let .claim(_, companionPubB64) = companionReqs[0] else {
            Issue.record("companion did not claim"); return
        }

        // 2. Run the host against a mock that returns THAT companion pubkey,
        //    but the host mints its own key — so its derived key won't match
        //    the fixed `host` above. To make the vectors line up we instead
        //    derive the expected fingerprint independently from the
        //    companion's real key and the fixed host secret.
        let companionRawPub = Data(base64Encoded: companionPubB64)!
        let companionPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: companionRawPub)
        let expectedKey = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host,
            peerPublic: companionPub,
            roomID: Self.roomUUID
        )
        let expectedFp = PairingFingerprint.bytes(
            kPair: expectedKey,
            roomIDBytes: PairingKeyAgreement.roomIDBytes(Self.roomUUID)
        )
        // The companion derived from (companion_secret, host_public) — i.e.
        // the same shared secret. Its fingerprint must equal the independent
        // (host_secret, companion_public) derivation.
        #expect(companionEstablished.fingerprint == expectedFp)
    }

    // MARK: - Typed relay failures surface as typed errors

    @Test
    func badCodeSurfacesAsTypedError() async throws {
        let mock = MockHTTP([.failure(.badCode)])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.relay(.badCode)) {
            _ = try await client.runCompanion(pairingCode: "999999", sleep: Self.instantSleep)
        }
    }

    @Test
    func usedOrExpiredCodeSurfacesAsTypedError() async throws {
        let mock = MockHTTP([.failure(.codeUsedOrExpired)])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.relay(.codeUsedOrExpired)) {
            _ = try await client.runCompanion(pairingCode: "123456", sleep: Self.instantSleep)
        }
    }

    @Test
    func fingerprintMismatchOnConfirmSurfaces() async throws {
        let host = try Self.hostSecret()
        let hostPubB64 = host.publicKey.rawRepresentation.base64EncodedString()
        let mock = MockHTTP([
            .claimed(roomID: Self.roomUUID.uuidString, hostPublicKey: hostPubB64),
            .failure(.fingerprintMismatch),
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.relay(.fingerprintMismatch)) {
            _ = try await client.runCompanion(pairingCode: "123456", sleep: Self.instantSleep)
        }
    }

    @Test
    func hostPollForbiddenSurfaces() async throws {
        let mock = MockHTTP([
            .opened(
                roomID: Self.roomUUID.uuidString,
                pairingCode: "428913",
                expiresAt: "2026-06-01T00:05:00Z",
                hostPollToken: "host-poll-token"
            ),
            .failure(.forbidden),
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.relay(.forbidden)) {
            _ = try await client.runHost(sleep: Self.instantSleep)
        }
    }

    // MARK: - Malformed relay output is rejected, not silently accepted

    @Test
    func malformedRoomIDIsRejected() async throws {
        let host = try Self.hostSecret()
        let hostPubB64 = host.publicKey.rawRepresentation.base64EncodedString()
        let mock = MockHTTP([
            .claimed(roomID: "not-a-uuid", hostPublicKey: hostPubB64),
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.malformedRoomID) {
            _ = try await client.runCompanion(pairingCode: "123456", sleep: Self.instantSleep)
        }
    }

    @Test
    func malformedPeerKeyIsRejected() async throws {
        let mock = MockHTTP([
            .claimed(roomID: Self.roomUUID.uuidString, hostPublicKey: "not-base64-32-bytes"),
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.malformedPeerKey) {
            _ = try await client.runCompanion(pairingCode: "123456", sleep: Self.instantSleep)
        }
    }

    // MARK: - Poll exhaustion -> timeout

    @Test
    func hostPollTimesOutAfterMaxPolls() async throws {
        let mock = MockHTTP([
            .opened(
                roomID: Self.roomUUID.uuidString,
                pairingCode: "428913",
                expiresAt: "2026-06-01T00:05:00Z",
                hostPollToken: "host-poll-token"
            ),
            .awaitingClaim,
            .awaitingClaim,
            .awaitingClaim,
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.pollTimedOut) {
            _ = try await client.runHost(maxPolls: 3, sleep: Self.instantSleep)
        }
    }

    // MARK: - Wrong-shape response (transport adapter bug) is rejected

    @Test
    func wrongShapeResponseIsUnexpected() async throws {
        // /pair/claim answered with an `opened` shape — an adapter bug.
        let mock = MockHTTP([
            .opened(roomID: Self.roomUUID.uuidString, pairingCode: "1", expiresAt: "x", hostPollToken: "t"),
        ])
        let client = PairingClient(http: mock)
        await #expect(throws: PairingError.unexpectedResponse) {
            _ = try await client.runCompanion(pairingCode: "123456", sleep: Self.instantSleep)
        }
    }
}
