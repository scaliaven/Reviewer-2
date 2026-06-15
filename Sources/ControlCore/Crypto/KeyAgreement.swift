import Foundation
import CryptoKit

/// X25519 ECDH + HKDF-SHA256 key derivation for a Pairing's symmetric key
/// `K_pair`.
///
/// Implements the key-derivation contract in
/// docs/design/pairing.md §5.2 (handshake steps 4–5) and §5.3
/// ("Key derivation and storage"):
///
/// ```
/// K_pair = HKDF-SHA256(
///   IKM  = X25519(own_secret, peer_public)   // 32-byte raw shared secret
///   salt = room_id RAW bytes                 // the 16 raw bytes of the room UUID
///   info = ASCII "control-tower v1 pair"
///   L    = 32)                               // 256-bit AES key
/// ```
///
/// The Hub mediates message-passing but never sees either private key
/// (§5.2). `K_pair` is the AES-256-GCM key for every subsequent frame
/// (§5.3 / `FrameCodec`).
public enum PairingKeyAgreement {

    /// The exact ASCII `info` literal mixed into the HKDF derivation.
    /// Versioned so a future `control-tower v2 pair` can be introduced
    /// without ambiguity (docs/design/pairing.md §5.3).
    public static let hkdfInfo = "control-tower v1 pair"

    /// The room id is a UUID; its 16 raw bytes (NOT the 36-char hyphenated
    /// string) are the HKDF salt (docs/design/pairing.md §5.3).
    public static let roomIDByteCount = 16

    /// Errors raised by the key-agreement layer.
    public enum CryptoError: Error, Equatable {
        /// `room_id` was not exactly 16 raw bytes.
        case invalidRoomIDLength(Int)
    }

    /// Generates a fresh ephemeral X25519 keypair (the `EK_h` / `EK_c` of
    /// docs/design/pairing.md §5.2). These are single-use per handshake
    /// and zeroised after `K_pair` is derived (handshake step 9).
    public static func generateEphemeralKeyPair() -> Curve25519.KeyAgreement.PrivateKey {
        Curve25519.KeyAgreement.PrivateKey()
    }

    /// Raw 16 bytes of a room `UUID`, in big-endian order — the canonical
    /// HKDF salt. Use this so the salt is always the binary UUID, never its
    /// hyphenated text form (docs/design/pairing.md §5.3).
    public static func roomIDBytes(_ uuid: UUID) -> Data {
        let u = uuid.uuid
        return Data([
            u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7,
            u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15,
        ])
    }

    /// Derives `K_pair` from an own X25519 secret and the peer's public
    /// key. Both sides of the handshake compute the identical key because
    /// X25519 is symmetric in (own_secret, peer_public).
    ///
    /// - Parameters:
    ///   - ownSecret: this device's ephemeral X25519 private key.
    ///   - peerPublic: the peer's ephemeral X25519 public key.
    ///   - roomIDBytes: the 16 raw bytes of the room UUID (the HKDF salt).
    /// - Returns: the 256-bit `K_pair` symmetric key.
    public static func deriveSharedKey(
        ownSecret: Curve25519.KeyAgreement.PrivateKey,
        peerPublic: Curve25519.KeyAgreement.PublicKey,
        roomIDBytes: Data
    ) throws -> SymmetricKey {
        guard roomIDBytes.count == roomIDByteCount else {
            throw CryptoError.invalidRoomIDLength(roomIDBytes.count)
        }
        // IKM = the 32-byte raw X25519 shared secret.
        let sharedSecret = try ownSecret.sharedSecretFromKeyAgreement(with: peerPublic)
        // K_pair = HKDF-SHA256(IKM, salt = room_id, info = ASCII, L = 32).
        return sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: roomIDBytes,
            sharedInfo: Data(hkdfInfo.utf8),
            outputByteCount: 32
        )
    }

    /// Convenience overload taking a `UUID` room id and converting to its
    /// raw 16-byte salt internally.
    public static func deriveSharedKey(
        ownSecret: Curve25519.KeyAgreement.PrivateKey,
        peerPublic: Curve25519.KeyAgreement.PublicKey,
        roomID: UUID
    ) throws -> SymmetricKey {
        try deriveSharedKey(
            ownSecret: ownSecret,
            peerPublic: peerPublic,
            roomIDBytes: roomIDBytes(roomID)
        )
    }
}
