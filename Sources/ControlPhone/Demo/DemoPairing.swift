import Foundation
import ControlCore
import CryptoKit

/// Builds a matched Host + Companion `EstablishedPairing` **on one device**,
/// for the demo loopback that runs without a deployed relay.
///
/// Both ends run the *real* derivation — two ephemeral X25519 keypairs, the
/// genuine `PairingKeyAgreement.deriveSharedKey` (HKDF-SHA256), the genuine
/// `PairingFingerprint` — so the crypto exercised here is identical to the
/// production path. What it short-circuits is only the *network* half: there
/// is no Hub, no six-digit code crossing the wire, no out-of-band fingerprint
/// compare. The real handshake (`PairingClient` + the relay `/pair/*` routes)
/// replaces this; `DemoPairing` exists so the approve/deny round-trip is
/// runnable and demonstrable on a single phone in the simulator.
public enum DemoPairing {

    /// A Host/Companion pair that share one derived `K_pair`.
    public struct Pair: Sendable {
        public let host: EstablishedPairing
        public let companion: EstablishedPairing
        /// The 6-word verification fingerprint both ends render identically.
        public var fingerprintWords: [String] { companion.fingerprintWords }
    }

    /// Derives a fresh demo pairing. Both sides compute `K_pair`
    /// independently from the swapped public keys and agree (X25519 is
    /// symmetric), exactly as in the real handshake.
    public static func make(pairingID: String? = nil) -> Pair {
        let id = pairingID ?? "demo-" + UUID().uuidString
        let hostSecret = PairingKeyAgreement.generateEphemeralKeyPair()
        let companionSecret = PairingKeyAgreement.generateEphemeralKeyPair()
        let roomID = UUID()
        let roomIDBytes = PairingKeyAgreement.roomIDBytes(roomID)

        // roomIDBytes is always exactly 16 bytes, so derivation cannot throw
        // here; both derivations yield the identical key.
        let kHost = try! PairingKeyAgreement.deriveSharedKey(
            ownSecret: hostSecret,
            peerPublic: companionSecret.publicKey,
            roomIDBytes: roomIDBytes)
        let kCompanion = try! PairingKeyAgreement.deriveSharedKey(
            ownSecret: companionSecret,
            peerPublic: hostSecret.publicKey,
            roomIDBytes: roomIDBytes)

        let fp = PairingFingerprint.bytes(kPair: kHost, roomIDBytes: roomIDBytes)
        let words = PairingFingerprint.words(kPair: kHost, roomIDBytes: roomIDBytes)

        func pairing(_ side: PairingSide, _ key: SymmetricKey) -> EstablishedPairing {
            EstablishedPairing(
                pairingID: id,
                roomID: roomID,
                kPair: key,
                fingerprint: fp,
                fingerprintWords: words,
                token: "demo-\(side.rawValue)",
                side: side)
        }

        return Pair(
            host: pairing(.host, kHost),
            companion: pairing(.companion, kCompanion))
    }
}
