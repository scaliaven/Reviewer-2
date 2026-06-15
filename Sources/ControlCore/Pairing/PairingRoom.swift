import Foundation

// MARK: - Mac-hosted, relay-free pairing room
//
// `PairingRoom` is the on-Mac mirror of the Cloudflare `PairRoom` Durable
// Object (relay/src/pairRoom.ts) for the LAN, relay-free path
// (docs/design/pairing.md §5; local-first invariant #5). Today the six-digit
// handshake hard-requires the relay; this actor lets the Mac *itself* serve
// the four handshake routes over the LAN so a paired iPhone can complete the
// `open → claim → poll → confirm` exchange with no relay and no internet.
//
// It mirrors ONLY the four handshake operations of the Durable Object —
// `handleOpen` / `handleClaim` / `handlePoll` / `handleConfirm`. Everything
// post-pairing (websocket forwarding, the ≤24h outbox, APNs wakes, token
// refresh/revoke) lives elsewhere and is deliberately NOT reproduced here.
//
// One `PairingRoom` instance models exactly ONE pairing attempt — the same
// scoping the relay achieves by deriving a distinct Durable Object id per
// `room_id`. The Mac creates a fresh `PairingRoom` per attempt and discards
// it once the handshake terminates (success, fingerprint mismatch wipe, or
// abandonment). The shapes returned here are the SAME typed
// `PairingResponse` cases the relay-backed `URLSessionPairingHTTP` adapter
// produces, so `PairingClient.runHost` / `runCompanion` drive this room
// byte-for-byte identically to the relay — only the transport differs.
//
// State invariants worth restating from pairRoom.ts:
//   - the pairing code is single-use and TTL-bounded (`codeTTL`);
//   - failed `claim`s are capped at `maxClaimAttempts`, and hitting the cap
//     invalidates the code (so a brute-forcer cannot succeed after lockout);
//   - tokens mint only when BOTH `fp_hash` values are present AND byte-equal;
//   - a fingerprint mismatch WIPES the room (possible MITM; pairing.md §4.10).
//
// `Foundation`-only and platform-guard-free: the Mac Host owns the room, but
// the type carries no AppKit/UIKit/CryptoKit dependency so it links in
// `swift build` on any platform and is exercised by the Foundation-only
// `ControlCoreTests`. (X25519 key *validity* is checked structurally here —
// base64 that decodes to exactly 32 bytes — matching `isBase64X25519Pubkey`
// in relay/src/types.ts; the cryptographic curve check happens in
// `PairingClient.parsePeerKey` / the tests, which import CryptoKit.)
public actor PairingRoom {

    // MARK: Constants (mirror pairRoom.ts)

    /// Pairing-code lifetime. pairRoom.ts `PAIRING_CODE_TTL_MS = 5 * 60_000`
    /// (pairing.md §5.2 / §6 item 3). After this the code is `codeUsedOrExpired`.
    private static let codeTTL: TimeInterval = 300

    /// Failed-`claim` lockout. pairRoom.ts `MAX_CLAIM_ATTEMPTS = 5`
    /// (pairing.md §6 item 9): caps brute force on the ~20-bit code window.
    /// On reaching the cap we ALSO invalidate the code (single-use on lockout).
    private static let maxClaimAttempts = 5

    // MARK: Single-room state (mirrors RoomState in pairRoom.ts)
    //
    // `nil` `roomID` == the fresh/empty room (no `/pair/open` yet). A
    // fingerprint mismatch resets EVERY field below back to this empty state.

    /// Hub-issued room id (UUID). The relay derives the Durable Object from a
    /// client-supplied `room_id`; here the room mints its own at `open`, since
    /// there is no addressing layer above it. Its presence is the "a pairing
    /// is in progress" sentinel.
    private var roomID: UUID?

    /// The six decimal digits the Host shows and the Companion claims.
    private var pairingCode: String?

    /// Absolute expiry of `pairingCode` (`open` time + `codeTTL`).
    private var codeExpiresAt: Date?

    /// Set true once the code is consumed by a successful `claim` — or by a
    /// lockout (so a brute-forcer cannot redeem a guess made after the cap).
    private var codeClaimed: Bool = false

    /// Count of failed `claim`s; `>= maxClaimAttempts` ⇒ `rateLimited`.
    private var claimFailedAttempts: Int = 0

    /// Host's base64 X25519 public key, captured at `open`. Returned to the
    /// Companion by `claim` so it can derive `K_pair`.
    private var hostPubkey: String?

    /// Companion's base64 X25519 public key, captured at `claim`. Returned to
    /// the Host by `poll` so IT can derive `K_pair`. Its presence is also the
    /// "claim completed" sentinel used by `poll` and `confirm`.
    private var companionPubkey: String?

    /// Opaque bearer the Host presents to `poll` to read `companionPubkey`
    /// back (pairing.md §5.2 step 4a). Distinct from the post-confirm tokens;
    /// cleared on `confirm` success so the poll surface closes.
    private var hostPollToken: String?

    /// The two `fp_hash` confirmations. Tokens mint only when both are present
    /// and byte-equal.
    private var hostFpHash: String?
    private var companionFpHash: String?

    /// Hub-issued pairing id (UUIDv4), minted with the tokens at the moment
    /// both fingerprints match. Its presence is the "tokens exist" sentinel.
    private var pairingID: String?

    /// The two scoped bearer tokens minted at `confirm`.
    private var hostToken: String?
    private var companionToken: String?

    // MARK: Time source

    /// Injectable clock so tests can drive TTL expiry deterministically. The
    /// reducer-style purity of `SessionLedger` is not required here (this is
    /// stateful, single-room I/O surface), but we still keep the clock out of
    /// the body and behind a `@Sendable` closure.
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    // MARK: - Dispatch

    /// Drive one handshake request to its typed response. Pure routing — each
    /// case mirrors the same-named `handle*` method in pairRoom.ts.
    public func handle(_ request: PairingRequest) async -> PairingResponse {
        switch request {
        case let .open(hostPublicKey):
            return handleOpen(hostPublicKey: hostPublicKey)
        case let .claim(pairingCode, companionPublicKey):
            return handleClaim(pairingCode: pairingCode, companionPublicKey: companionPublicKey)
        case let .poll(roomID, hostPollToken):
            return handlePoll(roomID: roomID, hostPollToken: hostPollToken)
        case let .confirm(roomID, side, fpHash):
            return handleConfirm(roomID: roomID, side: side, fpHash: fpHash)
        }
    }

    // MARK: - pair/open (pairRoom.ts handleOpen)

    /// Host kicks off pairing (pairing.md §5.2 steps 1-2). Validates the
    /// host pubkey, refuses a second `open` on an already-live room, then
    /// mints the code + poll token and returns the invitation.
    private func handleOpen(hostPublicKey: String) -> PairingResponse {
        // `isBase64X25519Pubkey` (relay/src/types.ts): base64 → exactly 32 raw
        // bytes. The curve-point check happens downstream in the client.
        guard Self.isBase64X25519Pubkey(hostPublicKey) else {
            return .failure(.other("bad_host_pubkey"))
        }
        // pairRoom.ts returns 409 `room_already_exists` if state already
        // exists for this DO. One `PairingRoom` == one attempt, so a second
        // open is a caller bug, not a re-mint path.
        if roomID != nil {
            return .failure(.other("room_already_exists"))
        }

        let mintedRoomID = UUID()
        let code = Self.mintPairingCode()
        let expiry = now().addingTimeInterval(Self.codeTTL)
        let pollToken = Self.mintToken()

        roomID = mintedRoomID
        pairingCode = code
        codeExpiresAt = expiry
        codeClaimed = false
        claimFailedAttempts = 0
        hostPubkey = hostPublicKey
        hostPollToken = pollToken

        return .opened(
            roomID: mintedRoomID.uuidString,
            pairingCode: code,
            // Reuse the project's single millis-precision RFC3339 formatter
            // (the same one the relay's toISOString() shape round-trips through)
            // rather than allocating a fresh ISO8601DateFormatter here.
            expiresAt: HookCodec.encodeRFC3339(expiry),
            hostPollToken: pollToken
        )
    }

    // MARK: - pair/claim (pairRoom.ts handleClaim)

    /// Companion presents the six-digit code (pairing.md §5.2 step 3).
    /// Ordering of the guards matches pairRoom.ts exactly: lockout, then
    /// already-claimed, then expiry, then the constant-time code compare.
    private func handleClaim(pairingCode submittedCode: String, companionPublicKey: String) -> PairingResponse {
        // Shape guards run BEFORE any state mutation (mirrors pairRoom.ts
        // `isPairingCode`): a malformed-shape code is `bad_pairing_code`, never a
        // consumed claim attempt — so a buggy/hostile peer can't burn the
        // lockout budget (and brick the code) with wrong-length junk, and the
        // typed error matches the relay path.
        guard submittedCode.count == 6, submittedCode.allSatisfy(\.isNumber) else {
            return .failure(.other("bad_pairing_code"))
        }
        guard Self.isBase64X25519Pubkey(companionPublicKey) else {
            return .failure(.other("bad_companion_pubkey"))
        }
        guard let storedCode = pairingCode, codeExpiresAt != nil else {
            return .failure(.other("room_not_found"))
        }
        // Lockout first — once tripped it dominates every other outcome.
        if claimFailedAttempts >= Self.maxClaimAttempts {
            return .failure(.rateLimited)
        }
        if codeClaimed {
            return .failure(.codeUsedOrExpired)
        }
        if let expiry = codeExpiresAt, now() > expiry {
            return .failure(.codeUsedOrExpired)
        }
        // Constant-time compare so a timing side-channel can't leak the code.
        if !Self.constantTimeEq(submittedCode, storedCode) {
            claimFailedAttempts += 1
            // Single-use on lockout (pairRoom.ts): invalidate the code so a
            // guess made elsewhere can't be redeemed after the cap is hit.
            if claimFailedAttempts >= Self.maxClaimAttempts {
                codeClaimed = true
            }
            return .failure(.badCode)
        }

        codeClaimed = true
        companionPubkey = companionPublicKey
        return .claimed(roomID: roomID?.uuidString ?? "", hostPublicKey: hostPubkey ?? "")
    }

    // MARK: - pair/poll (pairRoom.ts handlePoll)

    /// Host reads `companionPubkey` back (pairing.md §5.2 step 4a),
    /// authenticated by the poll token from `open`. 202-equivalent
    /// `.awaitingClaim` until the Companion has claimed; then the pubkey.
    ///
    /// `roomID` from the request is accepted but not re-checked: a single
    /// `PairingRoom` IS the room, so authentication is the poll token alone,
    /// exactly as pairRoom.ts gates on the bearer rather than the path id.
    private func handlePoll(roomID requestRoomID: String, hostPollToken submittedToken: String) -> PairingResponse {
        _ = requestRoomID
        guard roomID != nil else {
            return .failure(.other("room_not_found"))
        }
        // Empty bearer, no stored token (already cleared at confirm), or a
        // mismatch all collapse to `forbidden` — the relay distinguishes
        // 401 missing_bearer from 403 forbidden, but both map through the
        // client's `mapFailure` to `.forbidden`, so we surface one shape.
        guard !submittedToken.isEmpty,
              let stored = hostPollToken,
              Self.constantTimeEq(submittedToken, stored)
        else {
            return .failure(.forbidden)
        }

        guard let companion = companionPubkey else {
            return .awaitingClaim
        }
        return .companionJoined(companionPublicKey: companion)
    }

    // MARK: - pair/confirm (pairRoom.ts handleConfirm)

    /// Fingerprint exchange + token mint (pairing.md §5.2 step 8). The first
    /// side to confirm gets `.awaitingPeer` and re-POSTs the SAME `fp_hash`
    /// until the peer confirms and tokens mint. A mismatch between the two
    /// sides WIPES the room (possible MITM; pairing.md §4.10).
    private func handleConfirm(roomID requestRoomID: String, side: PairingSide, fpHash: String) -> PairingResponse {
        _ = requestRoomID
        // fp_hash must be 64 lowercase hex (mirrors pairRoom.ts `isFpHash`).
        // Reject malformed shapes with `bad_fp_hash` BEFORE storing or comparing
        // them, so a garbage value can't drive the destructive fingerprint-
        // mismatch wipe down a path the relay would have refused outright.
        guard fpHash.count == 64,
              fpHash.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) })
        else {
            return .failure(.other("bad_fp_hash"))
        }
        guard roomID != nil else {
            return .failure(.other("room_not_found"))
        }
        // The Companion must have claimed (and thus published its pubkey)
        // before either side can confirm.
        guard companionPubkey != nil else {
            return .failure(.other("claim_not_completed"))
        }

        // Store this side's fp_hash. A second, DIFFERENT value from the same
        // side is a confused-client retry; reject it rather than overwrite
        // (pairRoom.ts `fp_hash_mismatch_with_prior`).
        switch side {
        case .host:
            if let prior = hostFpHash, prior != fpHash {
                return .failure(.other("fp_hash_mismatch_with_prior"))
            }
            hostFpHash = fpHash
        case .companion:
            if let prior = companionFpHash, prior != fpHash {
                return .failure(.other("fp_hash_mismatch_with_prior"))
            }
            companionFpHash = fpHash
        }

        // Both sides in: compare and either wipe (mismatch) or mint (match).
        if let host = hostFpHash, let companion = companionFpHash {
            if !Self.constantTimeEq(host, companion) {
                // Possible MITM — wipe the whole room and require a re-pair
                // (pairing.md §4.10; pairRoom.ts deleteAll()).
                wipe()
                return .failure(.fingerprintMismatch)
            }
            if pairingID == nil {
                pairingID = UUID().uuidString
                hostToken = Self.mintToken()
                companionToken = Self.mintToken()
                // The poll token's job is done; clear it so a stale holder
                // can no longer read room state (pairing.md §5.2 step 4a).
                hostPollToken = nil
            }
        }

        guard let confirmedPairingID = pairingID else {
            return .awaitingPeer
        }
        let token = side == .host ? hostToken : companionToken
        return .confirmed(pairingID: confirmedPairingID, token: token ?? "")
    }

    // MARK: - Room wipe (fingerprint mismatch)

    /// Reset EVERY field back to the fresh/empty room. Mirrors pairRoom.ts's
    /// `deleteAll()` on a fingerprint mismatch: the attempt is poisoned, so a
    /// re-pair must start from a clean `/pair/open`.
    private func wipe() {
        roomID = nil
        pairingCode = nil
        codeExpiresAt = nil
        codeClaimed = false
        claimFailedAttempts = 0
        hostPubkey = nil
        companionPubkey = nil
        hostPollToken = nil
        hostFpHash = nil
        companionFpHash = nil
        pairingID = nil
        hostToken = nil
        companionToken = nil
    }

    // MARK: - Helpers

    /// 32 random bytes rendered base64url with no padding (mirrors
    /// pairRoom.ts `mintToken` / `bytesToBase64Url`). Used for the host poll
    /// token and the two post-confirm bearers; tokens carry no key material.
    private static func mintToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices { bytes[i] = rng.next() }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    /// Six decimal digits, zero-padded, UNIFORM in `[0, 1_000_000)` via
    /// rejection sampling (mirrors pairRoom.ts `mintPairingCode`). A plain
    /// `% 1_000_000` over a 32-bit window is slightly non-uniform
    /// (P≈0.99996); we reject the unaligned tail instead. Entropy is seeded
    /// from `SystemRandomNumberGenerator` (the platform CSPRNG), the
    /// constraint mandated for this code (CryptoKit is reserved for key
    /// validation in tests).
    private static func mintPairingCode() -> String {
        let cap: UInt32 = 1_000_000
        // Largest multiple of `cap` that fits in a 32-bit window.
        let bound = (UInt32.max / cap) * cap
        var rng = SystemRandomNumberGenerator()
        while true {
            let n = rng.next() as UInt32
            // Reject the unaligned tail [bound, 2^32) so the kept range is an
            // exact multiple of `cap` and `% cap` is perfectly uniform.
            if n < bound {
                return String(format: "%06u", n % cap)
            }
        }
    }

    /// Length-checked, constant-time equality over the UTF-8 bytes of two
    /// strings (mirrors pairRoom.ts `constantTimeEq`). Guards the code and
    /// token/fingerprint compares against timing side-channels. The length
    /// short-circuit leaks only length, never content.
    private static func constantTimeEq(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        if lhs.count != rhs.count { return false }
        var diff: UInt8 = 0
        for i in lhs.indices { diff |= lhs[i] ^ rhs[i] }
        return diff == 0
    }

    /// Structural X25519 pubkey check matching relay/src/types.ts
    /// `isBase64X25519Pubkey`: a non-empty base64 string that decodes to
    /// EXACTLY 32 raw bytes. The actual curve-point validity check is done by
    /// CryptoKit downstream (`PairingClient.parsePeerKey` / the tests); here
    /// we only reject obviously malformed keys before storing them.
    private static func isBase64X25519Pubkey(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        // Accept standard OR URL-safe base64, padded or unpadded — relay/src/
        // types.ts normalizes both ("Apple/iOS clients vary"). Map the URL-safe
        // alphabet back to standard and re-pad to a multiple of 4 before decoding
        // so a key the Cloudflare relay would accept isn't rejected on the LAN.
        var normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder != 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let raw = Data(base64Encoded: normalized) else { return false }
        return raw.count == 32
    }
}
