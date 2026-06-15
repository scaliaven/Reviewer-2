import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Cross-runtime known-answer test (KAT) for the unified pairing crypto.
///
/// Every constant below is a SHARED canonical vector: the exact same bytes are
/// pinned in the Python edge daemon's `tests/test_kat_interop.py`
/// (`remote-bridge/`). The vector was produced once by the Python
/// `controlbridge.crypto` module and is decoded here by the Swift
/// `ControlCore` crypto module. If either implementation drifts on ANY
/// byte-level decision — X25519 clamping, the HKDF salt/info, the fingerprint
/// hash input, the AAD field order/endianness, or the wire-frame offsets — one
/// of these assertions fails. That is the whole point: a Host (Swift) and a
/// remote edge (Python) MUST seal/open each other's frames, and the relay must
/// never be needed to translate (docs/design/pairing.md §5.3 / §5.4 / §5.11,
/// docs/design/ssh-bridge.md §5.4).
///
/// Vector provenance: derived via the full ECDH path from two FIXED X25519
/// private keys (`host_priv = 00..1f`, `companion_priv = 40..5f`); the frame
/// was sealed with a FIXED nonce (`00..0b`) so the wire bytes are
/// deterministic and can be hard-pinned.
@Suite("Crypto cross-runtime KAT")
struct CryptoInteropKATTests {

    // --- The shared canonical vector (identical to the Python KAT) ----------

    /// Host X25519 private key, raw 32 bytes (00..1f).
    static let hostPrivHex =
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
    /// Companion X25519 public key, raw 32 bytes (derived from priv 40..5f).
    static let companionPubHex =
        "79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a"
    /// Raw 16-byte room id (the HKDF salt).
    static let roomIDHex = "000102030405060708090a0b0c0d0e0f"
    static let pairingID = "pair-kat-0001"
    /// Direction byte 0x01 = Host -> Companion.
    static let direction: FrameCodec.Direction = .hostToCompanion

    /// Expected K_pair = HKDF-SHA256(X25519(host_priv, companion_pub),
    /// salt = room_id, info = "control-tower v1 pair", L = 32).
    static let expectedKPairHex =
        "29534d7dd61da66dc11e31c7a46e514b1cb06d95d83869346cb6c1917977bdc3"
    /// Expected fingerprint = SHA256(K_pair || room_id)[0:6].
    static let expectedFingerprintHex = "095b90eb6b86"
    /// The plaintext the frame carries.
    static let plaintextHex =
        "7b226b696e64223a22617070726f76616c5f726571756573746564222c22746f6f6c223a2242617368227d"
    /// The full sealed wire frame (event_class | seq | nonce | ct||tag).
    static let frameHex =
        "130000000000000001000102030405060708090a0b" +
        "2da133dd613f90e1f269119576afb27fa931b52785dfc2b976576eb995292a30" +
        "17a1547580e3808939f8e07b2bb403208f608c22b834bc91e6847e"

    // --- Derived test material ----------------------------------------------

    static func derivedKey() throws -> SymmetricKey {
        let host = try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: hex(hostPrivHex))
        let companionPub = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: hex(companionPubHex))
        return try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host,
            peerPublic: companionPub,
            roomIDBytes: hex(roomIDHex))
    }

    // MARK: - 1. ECDH + HKDF agree byte-for-byte with Python

    @Test
    func kPairMatchesPythonVector() throws {
        let key = try Self.derivedKey()
        let keyData = key.withUnsafeBytes { Data($0) }
        #expect(keyData == Self.hex(Self.expectedKPairHex))
    }

    // MARK: - 2. Fingerprint agrees byte-for-byte with Python

    @Test
    func fingerprintMatchesPythonVector() throws {
        let key = try Self.derivedKey()
        let fp = PairingFingerprint.bytes(kPair: key, roomIDBytes: Self.hex(Self.roomIDHex))
        #expect(fp == Self.hex(Self.expectedFingerprintHex))
    }

    // MARK: - 3. Swift opens a Python-sealed frame (wire + AAD + AES-GCM)

    @Test
    func opensPythonSealedFrame() throws {
        let key = try Self.derivedKey()
        let plaintext = try FrameCodec.open(
            frame: Self.hex(Self.frameHex),
            key: key,
            pairingID: Self.pairingID,
            expectedDirection: Self.direction)
        #expect(plaintext == Self.hex(Self.plaintextHex))
    }

    // MARK: - 4. The routing header the Hub reads matches the vector

    @Test
    func headerExposesEventClassAndSeq() throws {
        let header = try FrameCodec.readHeader(Self.hex(Self.frameHex))
        #expect(header.eventClass == 0x13)  // APPROVAL_REQUEST (§5.11)
        #expect(header.seq == 1)
    }

    // MARK: - 5. AAD direction binding holds across the runtime boundary

    @Test
    func pythonFrameWithWrongExpectedDirectionIsRejected() throws {
        let key = try Self.derivedKey()
        // The Python frame was sealed Host->Companion; an opener expecting the
        // opposite direction must get a tag mismatch, not plaintext.
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: Self.hex(Self.frameHex),
                key: key,
                pairingID: Self.pairingID,
                expectedDirection: .companionToHost)
        }
    }

    // MARK: - hex helper

    static func hex(_ s: String) -> Data {
        var out = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            out.append(UInt8(s[idx..<next], radix: 16)!)
            idx = next
        }
        return out
    }
}
