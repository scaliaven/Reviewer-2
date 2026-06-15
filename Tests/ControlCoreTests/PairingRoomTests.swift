import XCTest
import Foundation
@testable import ControlCore

/// Tests for the relay-FREE LAN pairing server: `PairingRoom` (the actor that
/// re-implements the four authoritative `/pair/*` handshake routes locally,
/// mirroring relay/src/pairRoom.ts `handleOpen` / `handleClaim` / `handlePoll`
/// / `handleConfirm`) and `LocalPairingHTTP` (the `PairingHTTP` adapter that
/// routes a typed `PairingRequest` to `room.handle(_:)` instead of over a
/// network socket).
///
/// This is the local-first invariant (#5 / pairing.md §5 "LAN-direct"): the
/// Mac serves the handshake itself over the LAN so the iPhone pairs with NO
/// relay and NO internet. The server's wire semantics MUST be byte-for-byte
/// compatible with the relay's, so the SAME `PairingClient` state machine that
/// talks to Cloudflare drives the LAN path unchanged.
///
/// We assert:
///   - the full Host + Companion handshake run CONCURRENTLY against one shared
///     `PairingRoom` and both sides derive the identical `K_pair`/fingerprint
///     (pairing.md §5.2 steps 4-6) — the end-to-end proof that the local
///     server mirrors the relay's state machine,
///   - the claim-side guards: bad code (401 `bad_code` → `.badCode`), the
///     5-attempt lockout (pairing.md §6 item 9 → `.rateLimited`, and the code
///     is single-used on lockout so even the CORRECT code is then refused),
///     and the 5-minute TTL (410 `code_expired` → `.codeUsedOrExpired`),
///   - the poll-side guards: a wrong bearer is `forbidden`, and the poll
///     surface transitions `awaitingClaim` → `companionJoined` exactly when
///     `/pair/claim` stores the companion pubkey.
final class PairingRoomTests: XCTestCase {

    // MARK: - Fixtures

    /// A no-op sleep so the `PairingClient` poll/confirm retry loops run
    /// instantly under test (same injection point used in
    /// PairingClientTests). The handshake here completes in one round-trip per
    /// step against the shared room, so the loops never actually wait — but we
    /// still pass this so a stray retry can't block the test.
    static let instantSleep: @Sendable (Duration) async throws -> Void = { _ in }

    /// A monotone, manually-advanceable clock so the TTL test can jump past the
    /// code's 5-minute window deterministically. `PairingRoom` reads wall time
    /// only through its injected `now` closure (pairing.md §5.2 TTL), so the
    /// test owns the clock.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) { current = start }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(by seconds: TimeInterval) {
            lock.lock(); defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
        }
    }

    // MARK: - 1. Full handshake over one shared room

    /// The end-to-end LAN proof. One `PairingRoom` is fronted by two
    /// independent `LocalPairingHTTP` adapters (one for the Host, one for the
    /// Companion — exactly as a real Mac would: the Host serves the room and
    /// the iPhone hits the same routes). We run `runHost` and `runCompanion`
    /// CONCURRENTLY: the Host opens the room and surfaces the six digits via
    /// `onInvitation`; the Companion waits for those digits to appear, then
    /// claims them. Both sides exchange ephemeral X25519 keys through the room
    /// and must independently derive the identical `K_pair` + fingerprint
    /// (pairing.md §5.2 steps 4-6) and receive distinct, non-empty tokens.
    func test_fullHandshake_overSharedRoom_bothSidesDeriveSameKey() async throws {
        let room = PairingRoom()
        let hostHTTP = LocalPairingHTTP(room: room)
        let companionHTTP = LocalPairingHTTP(room: room)

        // The Host publishes the six digits here; the Companion polls until it
        // sees them (the LAN equivalent of the user reading the code off the
        // Mac screen and typing it on the phone).
        let code = PairingTestSupport.Box<String?>(nil)

        async let hostResult: EstablishedPairing = PairingClient(http: hostHTTP).runHost(
            onInvitation: { code.value = $0.pairingCode },
            sleep: Self.instantSleep
        )

        async let companionResult: EstablishedPairing = {
            // Wait for the Host's `onInvitation` to land the code. The Host
            // opens the room before its first poll, so this resolves almost
            // immediately; the bounded spin keeps the test from hanging if the
            // server contract regresses.
            var captured: String?
            for _ in 0..<10_000 {
                if let value = code.value { captured = value; break }
                await Task.yield()
            }
            let pairingCode = try XCTUnwrap(captured, "Host never surfaced a pairing code")
            return try await PairingClient(http: companionHTTP).runCompanion(
                pairingCode: pairingCode,
                sleep: Self.instantSleep
            )
        }()

        let host = try await hostResult
        let companion = try await companionResult

        // Both sides agreed on the SAME shared secret + fingerprint.
        XCTAssertEqual(host.kPair, companion.kPair, "K_pair diverged across sides")
        XCTAssertEqual(host.fingerprint, companion.fingerprint)
        XCTAssertEqual(host.fingerprintWords, companion.fingerprintWords)
        XCTAssertEqual(host.fingerprintWords.count, 6)

        // Roles are correct and the room/pairing identities agree.
        XCTAssertEqual(host.side, .host)
        XCTAssertEqual(companion.side, .companion)
        XCTAssertEqual(host.roomID, companion.roomID)
        XCTAssertEqual(host.pairingID, companion.pairingID)

        // Two scoped bearers were minted (pairing.md §5.2 step 8): non-empty
        // and distinct per side.
        XCTAssertFalse(host.token.isEmpty)
        XCTAssertFalse(companion.token.isEmpty)
        XCTAssertNotEqual(host.token, companion.token)
    }

    // MARK: - 2. Bad code is rejected

    /// `/pair/claim` with the WRONG six digits returns 401 `bad_code`, mapped
    /// to `.failure(.badCode)` (relay handleClaim). We drive the room directly:
    /// open it, read the real code off the `.opened` response, then claim with
    /// a deliberately different code.
    func test_badCode_returnsBadCode() async throws {
        let room = PairingRoom()

        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(_, pairingCode, _, _) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }

        let wrongCode = PairingTestSupport.differentCode(from: pairingCode)
        let claimed = await room.handle(
            .claim(pairingCode: wrongCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        XCTAssertEqual(claimed, .failure(.badCode))
    }

    // MARK: - 3. Lockout after five bad codes

    /// Mirrors relay `MAX_CLAIM_ATTEMPTS = 5` (pairing.md §6 item 9). Five wrong
    /// claims drive the attempt counter to the lockout threshold; the room then
    /// returns `.rateLimited`. Crucially, the relay marks the code single-used
    /// on lockout, so a SUBSEQUENT claim with the genuinely CORRECT code is
    /// ALSO refused — the attacker cannot benefit from a lucky guess after the
    /// window closes, and the Host must re-mint.
    func test_lockoutAfterFiveBadCodes() async throws {
        let room = PairingRoom()

        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(_, pairingCode, _, _) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }
        let wrongCode = PairingTestSupport.differentCode(from: pairingCode)

        // Five wrong claims. The relay returns `bad_code` until the counter
        // hits the cap, then `rate_limited`; the exact boundary (5th vs 6th) is
        // an impl detail, so we accept the lockout appearing on the 5th call or
        // a follow-up call, and assert it has appeared by the time we present
        // the correct code.
        var sawRateLimited = false
        for _ in 0..<5 {
            let result = await room.handle(
                .claim(pairingCode: wrongCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
            )
            if result == .failure(.rateLimited) { sawRateLimited = true }
            else { XCTAssertEqual(result, .failure(.badCode)) }
        }

        // A further wrong claim is unambiguously locked out.
        let afterLockout = await room.handle(
            .claim(pairingCode: wrongCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        XCTAssertEqual(afterLockout, .failure(.rateLimited))
        sawRateLimited = sawRateLimited || (afterLockout == .failure(.rateLimited))
        XCTAssertTrue(sawRateLimited, "lockout never produced .rateLimited")

        // Even the CORRECT code is now refused — the code was invalidated on
        // lockout (relay handleClaim single-use-on-lockout). It must NOT yield
        // a `.claimed`.
        let correctButLocked = await room.handle(
            .claim(pairingCode: pairingCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        if case .claimed = correctButLocked {
            XCTFail("correct code was accepted AFTER lockout: \(correctButLocked)")
        }
    }

    // MARK: - 4. Expired code is rejected

    /// The pairing code has a 5-minute TTL (relay `PAIRING_CODE_TTL_MS`,
    /// pairing.md §5.2). With a manually-advanced clock we open the room, jump
    /// past 300 s, then present the CORRECT code — it must be refused as
    /// expired (410 `code_expired` → `.codeUsedOrExpired`), proving the room
    /// reads time only through its injected `now` and enforces the TTL.
    func test_expiredCode() async throws {
        let clock = Clock(Date(timeIntervalSince1970: 1_000_000))
        let room = PairingRoom(now: { clock.now() })

        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(_, pairingCode, _, _) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }

        // Past the 5-minute window (plus a margin).
        clock.advance(by: 301)

        let claimed = await room.handle(
            .claim(pairingCode: pairingCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        XCTAssertEqual(claimed, .failure(.codeUsedOrExpired))
    }

    // MARK: - 5a. Poll forbidden with a bad bearer

    /// `/pair/poll` is authenticated by the `host_poll_token` minted at
    /// `/pair/open` (relay handlePoll). A wrong bearer is rejected 403
    /// `forbidden` → `.failure(.forbidden)`, never leaking room state.
    func test_pollForbiddenWithBadToken() async throws {
        let room = PairingRoom()

        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(roomID, _, _, validToken) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }

        let polled = await room.handle(
            .poll(roomID: roomID, hostPollToken: validToken + "-tampered")
        )
        XCTAssertEqual(polled, .failure(.forbidden))
    }

    // MARK: - 5b. Poll: awaiting-claim then companion-joined

    /// The poll surface transitions exactly with the companion's claim (relay
    /// handlePoll): BEFORE the Companion claims, the Host's authenticated poll
    /// returns 202 `awaiting_claim` → `.awaitingClaim`; AFTER `/pair/claim`
    /// stores the companion pubkey, the same poll returns 200 with that pubkey
    /// → `.companionJoined`, surfacing exactly the key the Companion published.
    func test_pollAwaitingThenJoined() async throws {
        let room = PairingRoom()

        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(roomID, pairingCode, _, pollToken) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }

        // Before any claim: the Host (valid bearer) sees `awaiting_claim`.
        let beforeClaim = await room.handle(.poll(roomID: roomID, hostPollToken: pollToken))
        XCTAssertEqual(beforeClaim, .awaitingClaim)

        // Companion claims with the correct code, publishing its pubkey.
        let companionPub = PairingTestSupport.freshPubKeyB64()
        let claimed = await room.handle(
            .claim(pairingCode: pairingCode, companionPublicKey: companionPub)
        )
        guard case .claimed = claimed else {
            return XCTFail("correct-code claim was not accepted: \(claimed)")
        }

        // The same poll now yields the companion's published pubkey verbatim.
        let afterClaim = await room.handle(.poll(roomID: roomID, hostPollToken: pollToken))
        XCTAssertEqual(afterClaim, .companionJoined(companionPublicKey: companionPub))
    }
}
