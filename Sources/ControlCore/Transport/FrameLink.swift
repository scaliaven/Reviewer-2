import Foundation
import CryptoKit

/// The seal/ingest engine that turns `ControlEvent`s into encrypted wire
/// frames and back, maintaining the per-(pairing, direction) sequence
/// counters and a replicated `SessionLedger` mirror.
///
/// This is the glue between three already-tested layers — the reducer
/// (`SessionLedger`), the AEAD codec (`FrameCodec`), and the envelope codec
/// (`HookCodec`) — and it is deliberately a **pure value type** so the full
/// approve/deny round-trip is exercised headlessly (no sockets) on the macOS
/// test runner.
///
/// One `FrameLink` represents *one end* of a Pairing. It is symmetric: the
/// Mac Host holds a `FrameLink` over its `host`-side `EstablishedPairing`
/// and the iPhone Companion holds one over its `companion`-side pairing.
/// Each:
///
///   - **`ingest(_:)`** opens an inbound frame under the direction it
///     *expects to receive* (`pairing.openDirection`), decodes the envelope,
///     and — for `event` envelopes — advances its `SessionLedger` mirror
///     through the single reducer surface (`SessionLedger.apply(_:at:)`,
///     docs/design/protocol.md §5.5). Replays (`seq ≤ lastInboundSeq`) are
///     dropped; a tag mismatch yields no plaintext and throws.
///   - **`seal(_:at:envelopeID:)`** wraps a `ControlEvent` in a v1
///     `HookEnvelope`, encodes it to NDJSON, and seals it under
///     `pairing.sealDirection` with the next outbound `seq` and the §5.11
///     `event_class` for that event (`ControlEventClass`).
///
/// Note the asymmetry of authority (protocol invariant #2): the Companion
/// *seals* its own decision frames here, but it does **not** apply them to
/// its mirror — its mirror only advances when the Host replicates the
/// resolved state back as an inbound `event` frame. The Mac is the sole
/// source of truth; `FrameLink` keeps that structural by only ever mutating
/// `ledger` from `ingest`, never from `seal`.
public struct FrameLink: Sendable {

    /// The established Pairing this end speaks over (`K_pair`, `pairing_id`,
    /// `side`, and the derived seal/open directions).
    public let pairing: EstablishedPairing

    /// The replicated session state. Advanced only by `ingest` of inbound
    /// `event` frames, through the canonical reducer. Read by the UI as a
    /// pure projection.
    public private(set) var ledger: SessionLedger

    /// The next sequence number this end will stamp on an outbound frame.
    /// Per-(pairing, direction) monotonic (docs/design/pairing.md §5.4).
    public private(set) var nextOutboundSeq: UInt64

    /// The highest inbound `seq` accepted so far, or `nil` before the first
    /// frame. Inbound frames with `seq ≤ lastInboundSeq` are dropped as
    /// replays (§5.4 / §5.7 RESUME semantics).
    public private(set) var lastInboundSeq: UInt64?

    public init(
        pairing: EstablishedPairing,
        ledger: SessionLedger = SessionLedger(),
        nextOutboundSeq: UInt64 = 0,
        lastInboundSeq: UInt64? = nil
    ) {
        self.pairing = pairing
        self.ledger = ledger
        self.nextOutboundSeq = nextOutboundSeq
        self.lastInboundSeq = lastInboundSeq
    }

    // MARK: - Outcomes & errors

    /// What `ingest` did with one inbound frame.
    public enum Inbound: Sendable, Equatable {
        /// An `event` envelope was applied to the mirror through the reducer.
        case applied(ControlEvent)
        /// The frame opened and decoded, but its `seq` was ≤ the highest
        /// already accepted: a replay. Dropped; the mirror is unchanged.
        case duplicate
        /// The frame opened and decoded but was not an `event` envelope
        /// (a greeting/request/reply); not part of session replication, so
        /// the mirror is unchanged. Its `seq` is still consumed.
        case ignored
    }

    /// Failures raised by `ingest`. Both leave the mirror untouched.
    public enum LinkError: Error, Equatable {
        /// AEAD open failed — tampered ciphertext, wrong key, wrong
        /// direction, wrong `seq`/`event_class`/`pairing_id`. No plaintext
        /// is produced (docs/design/pairing.md §5.4 / §5.14).
        case authenticationFailed
        /// The frame opened, but the plaintext was not a decodable v1
        /// `HookEnvelope`.
        case malformedEnvelope
    }

    // MARK: - Ingest (inbound frames → mirror)

    /// Opens, validates, and applies one inbound wire frame.
    ///
    /// - Throws: `LinkError.authenticationFailed` if the AEAD tag does not
    ///   verify (no plaintext leaks), `LinkError.malformedEnvelope` if the
    ///   decrypted bytes are not a v1 `HookEnvelope`.
    /// - Returns: how the frame was handled (`.applied` / `.duplicate` /
    ///   `.ignored`).
    @discardableResult
    public mutating func ingest(_ frame: Data) throws -> Inbound {
        // Open under the direction we EXPECT to receive. A swapped-direction
        // frame fails the tag check here and never yields plaintext (§5.4).
        let plaintext: Data
        do {
            plaintext = try FrameCodec.open(
                frame: frame,
                key: pairing.kPair,
                pairingID: pairing.pairingID,
                expectedDirection: pairing.openDirection
            )
        } catch {
            throw LinkError.authenticationFailed
        }

        // `seq` is bound into the AAD, so a successful open authenticates the
        // header's `seq`. Reading it now (post-open) is safe.
        let header = try FrameCodec.readHeader(frame)
        if let last = lastInboundSeq, header.seq <= last {
            return .duplicate
        }

        let envelope: HookEnvelope
        do {
            envelope = try HookCodec.decode(plaintext)
        } catch {
            throw LinkError.malformedEnvelope
        }

        // The frame is accepted: its seq is now the high-water mark, whether
        // or not it carries a replication event.
        lastInboundSeq = header.seq

        guard case let .event(event) = envelope.payload else {
            return .ignored
        }
        // The ONE mutation surface (§5.5): replicate Host state into the
        // mirror through the reducer, stamped with the envelope's `ts`.
        ledger.apply(event, at: envelope.ts)
        return .applied(event)
    }

    // MARK: - Seal (ControlEvent → outbound frame)

    /// Seals one `ControlEvent` into an outbound wire frame and advances the
    /// outbound sequence counter. Does **not** touch the mirror.
    ///
    /// - Parameters:
    ///   - event: the event to send (a Companion decision, or — when this
    ///     end is the Host — a replication event).
    ///   - timestamp: the envelope `ts` (the receiver's reducer uses it).
    ///   - envelopeID: the envelope `id` (a fresh per-message identifier).
    /// - Returns: the `FrameCodec` wire frame to hand to a transport.
    public mutating func seal(
        _ event: ControlEvent,
        at timestamp: Date,
        envelopeID: String
    ) throws -> Data {
        let envelope = HookEnvelope(
            kind: .event,
            id: envelopeID,
            ts: timestamp,
            payload: .event(event)
        )
        let plaintext = try HookCodec.encode(envelope)
        let seq = nextOutboundSeq
        let frame = try FrameCodec.seal(
            plaintext: plaintext,
            key: pairing.kPair,
            pairingID: pairing.pairingID,
            seq: seq,
            direction: pairing.sealDirection,
            eventClass: ControlEventClass.eventClass(for: event)
        )
        nextOutboundSeq = seq &+ 1
        return frame
    }

    // MARK: - Seal control frames (heartbeat, RESUME, RESET)

    /// Seals a transport-level `ControlFrame` (not a `ControlEvent`) and
    /// advances the outbound sequence counter.
    ///
    /// Control frames use `event_class = 0x01` so the Hub can identify them
    /// as control traffic without decrypting (§5.7).
    public mutating func sealControl(
        _ control: ControlFrame
    ) throws -> Data {
        let plaintext = control.encode()
        let seq = nextOutboundSeq
        let frame = try FrameCodec.seal(
            plaintext: plaintext,
            key: pairing.kPair,
            pairingID: pairing.pairingID,
            seq: seq,
            direction: pairing.sealDirection,
            eventClass: ControlEventClass.control
        )
        nextOutboundSeq = seq &+ 1
        return frame
    }

    // MARK: - Reset (§5.7)

    /// Resets the per-direction sequence counters to their initial state after a
    /// peer signals `RESET` (`ControlFrame.reset`, §5.7). The canonical case: the
    /// Host's outbound seq space was re-based by a process restart (a fresh
    /// `FrameLink` starts at 0) — or, in the limit, wrapped — so the seq it now
    /// stamps is *below* this end's `lastInboundSeq`. Without a reset, `ingest`
    /// would drop every fresh-seq frame as a replay (`seq ≤ lastInboundSeq`) and
    /// the mirror would never converge. The `ledger` mirror is deliberately left
    /// intact: the snapshot that follows the reset re-applies state through the
    /// reducer idempotently (§5.5).
    public mutating func reset() {
        nextOutboundSeq = 0
        lastInboundSeq = nil
    }
}
