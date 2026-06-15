import Foundation
import CryptoKit

// MARK: - Injected transport contract
//
// The six-digit handshake (docs/design/pairing.md §5.2) is a sequence of
// HTTP request/response round-trips against the Bridge Hub. We abstract the
// actual networking behind `PairingHTTP` so the handshake state machine is
// driven entirely by values and is unit-testable WITHOUT real sockets: a
// test injects a mock that returns the documented relay JSON shapes.
//
// Request/response shapes mirror relay/src/types.ts and the documented
// handshake routes:
//   POST /pair/open    {room_id?, host_pubkey}        -> {room_id, pairing_code, expires_at, host_poll_token}
//   POST /pair/claim   {pairing_code, companion_pubkey} -> {room_id, host_pubkey} | 401 bad_code | 410 used/expired
//   GET  /pair/poll?room_id  (Bearer host_poll_token)  -> 200 {companion_pubkey} | 202 awaiting_claim | 403 forbidden
//   POST /pair/confirm {room_id, side, fp_hash}        -> 202 {status:"awaiting_peer"} | 200 {pairing_id, token}

/// One pairing HTTP route, agnostic of the wire library underneath. The
/// adapter (URLSession on Mac/iOS, or a mock in tests) is responsible only
/// for moving these typed values across the network; all protocol logic
/// lives in `PairingClient`.
public enum PairingRequest: Sendable, Equatable {
    /// `POST /pair/open` — Host opens a fresh room (pairing.md §5.2 step 1).
    /// `hostPublicKey` is the base64 of the 32 raw X25519 public-key bytes.
    case open(hostPublicKey: String)

    /// `POST /pair/claim` — Companion presents the 6-digit code
    /// (pairing.md §5.2 step 3). `companionPublicKey` is base64 raw X25519.
    case claim(pairingCode: String, companionPublicKey: String)

    /// `GET /pair/poll?room_id=…` with `Authorization: Bearer <token>` —
    /// Host polls for the Companion's pubkey after showing the code
    /// (pairing.md §5.2 step 3, Host side). `hostPollToken` is the bearer.
    case poll(roomID: String, hostPollToken: String)

    /// `POST /pair/confirm` — fingerprint exchange + token mint
    /// (pairing.md §5.2 step 8).
    case confirm(roomID: String, side: PairingSide, fpHash: String)
}

/// The role a device plays in a Pairing. Mixed verbatim into the
/// `/pair/confirm` body (`side` field) and selects the frame direction the
/// device later seals/opens under (`FrameCodec.Direction`).
public enum PairingSide: String, Sendable, Equatable {
    case host
    case companion
}

/// A decoded pairing response. The transport adapter maps each HTTP
/// status+body into exactly one of these cases; `PairingClient` never sees
/// raw bytes or status codes.
public enum PairingResponse: Sendable, Equatable {
    /// 200 from `/pair/open`.
    case opened(roomID: String, pairingCode: String, expiresAt: String, hostPollToken: String)

    /// 200 from `/pair/claim`: the Companion learns the Host's pubkey.
    case claimed(roomID: String, hostPublicKey: String)

    /// 202 from `/pair/poll`: the Companion has not claimed yet.
    case awaitingClaim

    /// 200 from `/pair/poll`: the Host learns the Companion's pubkey.
    case companionJoined(companionPublicKey: String)

    /// 202 from `/pair/confirm`: this side confirmed, peer has not yet.
    case awaitingPeer

    /// 200 from `/pair/confirm`: both sides matched; tokens minted.
    case confirmed(pairingID: String, token: String)

    /// A typed transport-level error mapped from a non-2xx status (the
    /// `error` string carried in the relay's JSON body).
    case failure(PairingFailure)
}

/// Non-2xx outcomes the relay can return during the handshake, mapped from
/// HTTP status + the `{error:…}` body. `PairingClient` turns these into
/// `PairingError` so callers get a typed failure, never a silent retry loop.
public enum PairingFailure: Sendable, Equatable {
    /// 401 `bad_code` — wrong six digits (relay tracks a 5-attempt lockout).
    case badCode
    /// 410 — code already used or expired.
    case codeUsedOrExpired
    /// 429 `rate_limited` — too many failed claims; Host must re-mint.
    case rateLimited
    /// 403 — bearer cleared/forbidden (e.g. host_poll_token after confirm).
    case forbidden
    /// 409 `fingerprint_mismatch` — the two fp_hash values differed (MITM
    /// suspicion; pairing.md §4.10). Room is wiped; re-pair.
    case fingerprintMismatch
    /// Any other relay-reported error string (passed through verbatim).
    case other(String)
}

/// The minimal async transport the handshake runs over. Inject a real
/// URLSession-backed adapter in production and a deterministic mock in
/// tests. The implementation must NOT add protocol logic — it only carries
/// one `PairingRequest` to one `PairingResponse`.
public protocol PairingHTTP: Sendable {
    func send(_ request: PairingRequest) async throws -> PairingResponse
}

// MARK: - Result of a completed handshake

/// What a successful handshake yields on either side. The caller persists
/// `{pairingID, token}` plus `kPair` into the Keychain (pairing.md §5.3)
/// and shows `fingerprintWords` for the out-of-band match step.
public struct EstablishedPairing: Sendable, Equatable {
    /// Hub-issued `pairing_id` (UUIDv4) — the long-lived 1:1 relationship
    /// id (pairing.md §5.1). Also the `pairing_id` mixed into every frame's
    /// AAD (FrameCodec).
    public let pairingID: String

    /// The Hub-issued `room_id` (UUID). Its raw 16 bytes are the HKDF salt
    /// and part of the fingerprint input.
    public let roomID: UUID

    /// The derived per-Pairing symmetric key `K_pair` (pairing.md §5.3).
    /// Never leaves the device; the Hub never sees it.
    public let kPair: SymmetricKey

    /// The 6-byte verification fingerprint, `SHA256(K_pair || room_id)[0:6]`
    /// (pairing.md §5.2 step 6). Both sides compute it identically.
    public let fingerprint: Data

    /// The 6-word rendering of `fingerprint` shown on screen for the
    /// out-of-band "Match" tap (PairingFingerprint).
    public let fingerprintWords: [String]

    /// The Hub bearer token scoping this device to this Pairing's room
    /// (pairing.md §5.9). Authenticates the websocket only; carries no key
    /// material.
    public let token: String

    /// The frame direction this side seals under: Host seals
    /// Host→Companion, Companion seals Companion→Host (FrameCodec §5.4).
    public var sealDirection: FrameCodec.Direction {
        side == .host ? .hostToCompanion : .companionToHost
    }

    /// The frame direction this side expects to receive (the opposite of
    /// `sealDirection`). Used by `FrameCodec.open(expectedDirection:)`.
    public var openDirection: FrameCodec.Direction {
        side == .host ? .companionToHost : .hostToCompanion
    }

    public let side: PairingSide

    public init(
        pairingID: String,
        roomID: UUID,
        kPair: SymmetricKey,
        fingerprint: Data,
        fingerprintWords: [String],
        token: String,
        side: PairingSide
    ) {
        self.pairingID = pairingID
        self.roomID = roomID
        self.kPair = kPair
        self.fingerprint = fingerprint
        self.fingerprintWords = fingerprintWords
        self.token = token
        self.side = side
    }
}

// MARK: - Errors

/// Errors raised by `PairingClient`. Each maps a handshake invariant being
/// violated to a typed failure the UI can present (pairing.md §5.14).
public enum PairingError: Error, Equatable {
    /// The relay returned a typed failure (see `PairingFailure`).
    case relay(PairingFailure)
    /// A response of the wrong shape arrived for the request just sent
    /// (e.g. `/pair/open` answered with `claimed`). Indicates a transport
    /// adapter bug, not a user error.
    case unexpectedResponse
    /// A base64 pubkey from the relay was not a valid 32-byte X25519 key.
    case malformedPeerKey
    /// `room_id` from the relay was not a parseable UUID.
    case malformedRoomID
    /// The Host polled past the code's TTL without the Companion joining.
    case pollTimedOut
    /// The user did not confirm the fingerprint match.
    case userCancelled
}

// MARK: - The pairing client

/// Async client implementing BOTH roles of the six-digit handshake against
/// an injected `PairingHTTP` (docs/design/pairing.md §5.2).
///
/// It is an `actor` so the per-handshake ephemeral private key never
/// escapes to a second thread, and so a single instance cannot interleave
/// two handshakes. Each public entry point runs one full role end-to-end:
///
///   - `runHost(...)` performs open → poll-until-joined → confirm.
///   - `runCompanion(...)` performs claim → confirm.
///
/// The ephemeral X25519 keypair (`EK_h` / `EK_c`, pairing.md §5.2) is
/// minted inside the call and dropped when it returns (handshake step 9
/// zeroisation is best-effort in Swift — CryptoKit holds the key bytes; we
/// drop our only reference). `K_pair` and the fingerprint are derived with
/// the already-present `PairingKeyAgreement` / `PairingFingerprint`, keeping
/// this client free of crypto re-implementation.
public actor PairingClient {

    private let http: PairingHTTP

    public init(http: PairingHTTP) {
        self.http = http
    }

    // MARK: Host role

    /// What the Host surfaces to the user *after* `/pair/open` but *before*
    /// the Companion has joined: the six digits to type and the room id to
    /// embed in the QR. The caller renders these, then awaits the rest of
    /// the handshake via the continuation returned by `runHost`.
    public struct HostInvitation: Sendable, Equatable {
        public let roomID: UUID
        public let pairingCode: String
        public let expiresAt: String
    }

    /// Runs the Host side of the handshake to completion.
    ///
    /// 1. `POST /pair/open {host_pubkey}` → `{room_id, pairing_code,
    ///    host_poll_token}`. `onInvitation` is invoked synchronously with
    ///    the code/room so the UI can show the six digits + QR immediately.
    /// 2. `GET /pair/poll` on `pollInterval` until the Companion's pubkey
    ///    arrives (or `maxPolls` is exhausted → `pollTimedOut`).
    /// 3. Derive `K_pair` + fingerprint; `POST /pair/confirm {side:host}`,
    ///    retrying while the peer is still confirming, until tokens mint.
    ///
    /// - Parameters:
    ///   - pollInterval: spacing between `/pair/poll` calls (default 1s).
    ///   - maxPolls: how many polls before giving up (default 300 ≈ 5 min,
    ///     matching the code TTL).
    ///   - confirmRetryInterval: spacing while waiting for the peer to
    ///     confirm (default 1s).
    ///   - maxConfirmRetries: cap on confirm re-polls (default 300).
    ///   - onInvitation: invoked once, before polling, with the displayable
    ///     code + room id.
    ///   - sleep: injectable delay (nanoseconds) so tests run instantly.
    public func runHost(
        pollInterval: Duration = .seconds(1),
        maxPolls: Int = 300,
        confirmRetryInterval: Duration = .seconds(1),
        maxConfirmRetries: Int = 300,
        onInvitation: (@Sendable (HostInvitation) -> Void)? = nil,
        onFingerprintReady: (@Sendable ([String]) async -> Bool)? = nil,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> EstablishedPairing {
        let ownSecret = PairingKeyAgreement.generateEphemeralKeyPair()
        let hostPublicB64 = base64(ownSecret.publicKey.rawRepresentation)

        // Step 1 — open the room.
        let opened = try await http.send(.open(hostPublicKey: hostPublicB64))
        guard case let .opened(roomIDString, pairingCode, expiresAt, hostPollToken) = opened else {
            throw mapFailureOr(opened, .unexpectedResponse)
        }
        let roomID = try parseRoomID(roomIDString)
        onInvitation?(HostInvitation(roomID: roomID, pairingCode: pairingCode, expiresAt: expiresAt))

        // Step 2 — poll until the Companion has claimed and published its key.
        var companionPublic: Curve25519.KeyAgreement.PublicKey?
        for attempt in 0..<maxPolls {
            let polled = try await http.send(.poll(roomID: roomIDString, hostPollToken: hostPollToken))
            switch polled {
            case .awaitingClaim:
                if attempt + 1 < maxPolls { try await sleep(pollInterval) }
            case let .companionJoined(companionPublicKey):
                companionPublic = try parsePeerKey(companionPublicKey)
            default:
                throw mapFailureOr(polled, .unexpectedResponse)
            }
            if companionPublic != nil { break }
        }
        guard let peerPublic = companionPublic else { throw PairingError.pollTimedOut }

        // Steps 4-7 — derive, confirm.
        return try await deriveAndConfirm(
            ownSecret: ownSecret,
            peerPublic: peerPublic,
            roomID: roomID,
            roomIDString: roomIDString,
            side: .host,
            retryInterval: confirmRetryInterval,
            maxRetries: maxConfirmRetries,
            onFingerprintReady: onFingerprintReady,
            sleep: sleep
        )
    }

    // MARK: Companion role

    /// Runs the Companion side of the handshake to completion.
    ///
    /// 1. `POST /pair/claim {pairing_code, companion_pubkey}` →
    ///    `{room_id, host_pubkey}` (or a typed failure: bad code, used,
    ///    rate-limited).
    /// 2. Derive `K_pair` + fingerprint; `POST /pair/confirm
    ///    {side:companion}`, retrying while the Host is still confirming,
    ///    until tokens mint.
    ///
    /// `pairingCode` is the six digits the user typed (or scanned).
    public func runCompanion(
        pairingCode: String,
        confirmRetryInterval: Duration = .seconds(1),
        maxConfirmRetries: Int = 300,
        onFingerprintReady: (@Sendable ([String]) async -> Bool)? = nil,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> EstablishedPairing {
        let ownSecret = PairingKeyAgreement.generateEphemeralKeyPair()
        let companionPublicB64 = base64(ownSecret.publicKey.rawRepresentation)

        // Step 3 — claim the code.
        let claimed = try await http.send(
            .claim(pairingCode: pairingCode, companionPublicKey: companionPublicB64)
        )
        guard case let .claimed(roomIDString, hostPublicKey) = claimed else {
            throw mapFailureOr(claimed, .unexpectedResponse)
        }
        let roomID = try parseRoomID(roomIDString)
        let peerPublic = try parsePeerKey(hostPublicKey)

        // Steps 4-7 — derive, confirm.
        return try await deriveAndConfirm(
            ownSecret: ownSecret,
            peerPublic: peerPublic,
            roomID: roomID,
            roomIDString: roomIDString,
            side: .companion,
            retryInterval: confirmRetryInterval,
            maxRetries: maxConfirmRetries,
            onFingerprintReady: onFingerprintReady,
            sleep: sleep
        )
    }

    // MARK: - Shared derive + confirm (steps 4-9)

    private func deriveAndConfirm(
        ownSecret: Curve25519.KeyAgreement.PrivateKey,
        peerPublic: Curve25519.KeyAgreement.PublicKey,
        roomID: UUID,
        roomIDString: String,
        side: PairingSide,
        retryInterval: Duration,
        maxRetries: Int,
        onFingerprintReady: (@Sendable ([String]) async -> Bool)?,
        sleep: @Sendable (Duration) async throws -> Void
    ) async throws -> EstablishedPairing {
        let roomIDBytes = PairingKeyAgreement.roomIDBytes(roomID)

        // Steps 4-5 — both sides derive the identical K_pair.
        let kPair = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: ownSecret,
            peerPublic: peerPublic,
            roomIDBytes: roomIDBytes
        )

        // Step 6 — fingerprint + its SHA-256 hex (the value the relay
        // compares byte-for-byte across the two sides; pairing.md §5.2
        // step 8 / relay isFpHash = 64 lowercase hex).
        let fpBytes = PairingFingerprint.bytes(kPair: kPair, roomIDBytes: roomIDBytes)
        let fpWords = PairingFingerprint.words(kPair: kPair, roomIDBytes: roomIDBytes)
        let fpHash = sha256Hex(fpBytes)

        // Step 7 — ask the caller whether the fingerprint matches before
        // proceeding to confirm (pairing.md §5.2 step 7).
        if let onFingerprintReady {
            let proceed = await onFingerprintReady(fpWords)
            guard proceed else { throw PairingError.userCancelled }
        }

        // Step 8 — confirm. The first side to POST gets `awaitingPeer`
        // and re-POSTs the SAME fp_hash until the peer also confirms and the
        // Hub mints `{pairing_id, token}`.
        var established: (pairingID: String, token: String)?
        for attempt in 0..<maxRetries {
            let confirmed = try await http.send(
                .confirm(roomID: roomIDString, side: side, fpHash: fpHash)
            )
            switch confirmed {
            case .awaitingPeer:
                if attempt + 1 < maxRetries { try await sleep(retryInterval) }
            case let .confirmed(pairingID, token):
                established = (pairingID, token)
            default:
                throw mapFailureOr(confirmed, .unexpectedResponse)
            }
            if established != nil { break }
        }
        guard let result = established else { throw PairingError.pollTimedOut }

        // Step 9 — return; EK is dropped as `ownSecret` goes out of scope.
        return EstablishedPairing(
            pairingID: result.pairingID,
            roomID: roomID,
            kPair: kPair,
            fingerprint: fpBytes,
            fingerprintWords: fpWords,
            token: result.token,
            side: side
        )
    }

    // MARK: - Helpers

    /// Maps a `.failure` response into a `PairingError.relay`, otherwise
    /// returns the provided fallback (`unexpectedResponse`).
    private func mapFailureOr(_ response: PairingResponse, _ fallback: PairingError) -> PairingError {
        if case let .failure(failure) = response {
            return .relay(failure)
        }
        return fallback
    }

    private func parseRoomID(_ string: String) throws -> UUID {
        guard let uuid = UUID(uuidString: string) else { throw PairingError.malformedRoomID }
        return uuid
    }

    private func parsePeerKey(_ base64: String) throws -> Curve25519.KeyAgreement.PublicKey {
        guard let raw = Data(base64Encoded: base64), raw.count == 32,
              let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        else { throw PairingError.malformedPeerKey }
        return key
    }

    private func base64(_ data: Data) -> String {
        data.base64EncodedString()
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
