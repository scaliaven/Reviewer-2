import Foundation
import CryptoKit

/// Per-frame AEAD seal/open for the unified cipher used on every transport
/// leg (LAN, Hub websocket, remote daemon).
///
/// Implements the per-frame encryption contract in
/// docs/design/pairing.md §5.4 ("Per-frame encryption"), §5.11
/// ("Event-class taxonomy" — the `event_class` byte) and the canonical
/// frame layout the Hub routes on. AES-256-GCM under `K_pair`:
///
/// ```
/// direction byte: 0x01 = Host->Companion, 0x02 = Companion->Host
/// seq:         64-bit unsigned, big-endian, per-(pairing,direction) monotonic,
///              assigned by the transport (a parameter here, not minted inside).
/// event_class: 1 byte from the §5.11 taxonomy.
/// nonce:       12 bytes from a CSPRNG, FRESH per frame.
/// AAD = pairing_id(UTF-8) || seq(8 BE) || direction(1) || event_class(1)
/// ct||tag = AES_256_GCM_Seal(key=K_pair, nonce, plaintext, AAD)   // tag is 16 bytes
///
/// WIRE FRAME (bytes handed to the Hub; the Hub reads ONLY byte 0):
///   byte 0      : event_class (1 byte)        <-- relay reads ONLY this
///   bytes 1..8  : seq (8 bytes BE)
///   bytes 9..20 : nonce (12 bytes)
///   bytes 21..  : ciphertext || tag(16 bytes)
/// ```
///
/// The opener rebuilds the AAD from (pairing_id it holds, seq parsed from
/// the frame, the direction it *expects*, event_class = byte 0), verifies
/// the GCM tag, and on ANY tag mismatch DROPS the frame yielding no
/// plaintext.
public enum FrameCodec {

    /// Frame direction byte (docs/design/pairing.md §5.4).
    public enum Direction: UInt8, Sendable, Equatable {
        case hostToCompanion = 0x01
        case companionToHost = 0x02
    }

    /// Fixed sizes from the canonical frame contract.
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    /// Header = event_class(1) + seq(8) + nonce(12) = 21 bytes before ct.
    public static let headerByteCount = 1 + 8 + nonceByteCount

    /// Errors raised by the frame codec. `open` throws (never returns
    /// plaintext) on any verification failure.
    public enum FrameError: Error, Equatable {
        /// The frame is shorter than the fixed header + minimum tag.
        case frameTooShort(Int)
        /// AES-GCM authentication failed: tampered bytes, wrong key, wrong
        /// AAD (wrong direction / seq / event_class / pairing_id). The
        /// frame is dropped; no plaintext is produced.
        case authenticationFailed
    }

    // MARK: - AAD

    /// Builds the additional-authenticated-data exactly as the contract
    /// specifies: `pairing_id(UTF-8) || seq(8 BE) || direction(1) ||
    /// event_class(1)` (docs/design/pairing.md §5.4 + §5.11).
    static func makeAAD(
        pairingID: String,
        seq: UInt64,
        direction: Direction,
        eventClass: UInt8
    ) -> Data {
        var aad = Data()
        aad.append(Data(pairingID.utf8))
        aad.append(bigEndianBytes(seq))
        aad.append(direction.rawValue)
        aad.append(eventClass)
        return aad
    }

    // MARK: - Seal

    /// Seals `plaintext` into a wire frame. A fresh 12-byte CSPRNG nonce is
    /// generated for this frame (never reused under one key — §5.4).
    ///
    /// - Parameters:
    ///   - plaintext: the application bytes to encrypt.
    ///   - key: `K_pair` (the 256-bit AES key).
    ///   - pairingID: the pairing identifier (mixed into AAD only).
    ///   - seq: the transport-assigned per-(pairing,direction) sequence.
    ///   - direction: `0x01` Host→Companion or `0x02` Companion→Host.
    ///   - eventClass: the §5.11 event-class byte (byte 0 of the frame).
    /// - Returns: the wire frame bytes ready to hand to the Hub.
    public static func seal(
        plaintext: Data,
        key: SymmetricKey,
        pairingID: String,
        seq: UInt64,
        direction: Direction,
        eventClass: UInt8
    ) throws -> Data {
        let aad = makeAAD(
            pairingID: pairingID,
            seq: seq,
            direction: direction,
            eventClass: eventClass
        )
        // Fresh random 96-bit nonce per frame (CryptoKit's default Nonce()
        // draws from the system CSPRNG).
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var frame = Data(capacity: headerByteCount + sealed.ciphertext.count + tagByteCount)
        frame.append(eventClass)                                // byte 0
        frame.append(bigEndianBytes(seq))                       // bytes 1..8
        frame.append(contentsOf: nonce)                         // bytes 9..20
        frame.append(sealed.ciphertext)                         // bytes 21..
        frame.append(sealed.tag)                                // ... || tag(16)
        return frame
    }

    // MARK: - Open

    /// The non-secret header the Hub (and the opener) can read without the
    /// key: the routing `event_class` byte and the `seq`.
    public struct FrameHeader: Sendable, Equatable {
        public let eventClass: UInt8
        public let seq: UInt64
    }

    /// Parses the unauthenticated routing header (event_class + seq). This
    /// is exactly what the Hub reads — it touches byte 0 only for routing
    /// and never the key. Provided so a Swift relay shim can mirror the
    /// TypeScript `readEventClass`.
    public static func readHeader(_ frame: Data) throws -> FrameHeader {
        guard frame.count >= headerByteCount + tagByteCount else {
            throw FrameError.frameTooShort(frame.count)
        }
        let base = frame.startIndex
        let eventClass = frame[base]
        let seq = bigEndianUInt64(frame[(base + 1)..<(base + 9)])
        return FrameHeader(eventClass: eventClass, seq: seq)
    }

    /// Opens a wire frame. Rebuilds the AAD from (the `pairingID` the
    /// opener holds, the `seq` parsed from the frame, the
    /// `expectedDirection` the opener expects, and `event_class` = byte 0),
    /// verifies the GCM tag, and returns the plaintext only on success.
    ///
    /// On ANY tag mismatch — tampered ciphertext, wrong key, wrong
    /// direction, wrong seq, wrong pairing_id, or a rewritten event_class —
    /// this throws `FrameError.authenticationFailed` and yields no
    /// plaintext (docs/design/pairing.md §5.4: a swapped-direction relay
    /// cannot pass forgery; §5.11: a relay cannot rewrite the class byte).
    ///
    /// - Parameters:
    ///   - frame: the wire frame bytes received from the Hub.
    ///   - key: `K_pair`.
    ///   - pairingID: the pairing identifier the opener holds.
    ///   - expectedDirection: the direction the opener expects to receive.
    /// - Returns: the decrypted plaintext.
    public static func open(
        frame: Data,
        key: SymmetricKey,
        pairingID: String,
        expectedDirection: Direction
    ) throws -> Data {
        guard frame.count >= headerByteCount + tagByteCount else {
            throw FrameError.frameTooShort(frame.count)
        }
        let base = frame.startIndex
        let eventClass = frame[base]
        let seq = bigEndianUInt64(frame[(base + 1)..<(base + 9)])
        let nonceBytes = frame[(base + 9)..<(base + 9 + nonceByteCount)]
        let ciphertextAndTag = frame[(base + headerByteCount)...]
        let ciphertextEnd = ciphertextAndTag.endIndex - tagByteCount
        let ciphertext = frame[ciphertextAndTag.startIndex..<ciphertextEnd]
        let tag = frame[ciphertextEnd..<ciphertextAndTag.endIndex]

        let aad = makeAAD(
            pairingID: pairingID,
            seq: seq,
            direction: expectedDirection,
            eventClass: eventClass
        )

        do {
            let nonce = try AES.GCM.Nonce(data: Data(nonceBytes))
            let box = try AES.GCM.SealedBox(
                nonce: nonce,
                ciphertext: Data(ciphertext),
                tag: Data(tag)
            )
            // AES.GCM.open verifies the 16-byte tag against (key, nonce,
            // AAD) and throws if it does not match — strict verification,
            // no plaintext on failure.
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw FrameError.authenticationFailed
        }
    }

    // MARK: - Byte helpers

    static func bigEndianBytes(_ value: UInt64) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    static func bigEndianUInt64<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var value: UInt64 = 0
        for byte in bytes {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }
}
