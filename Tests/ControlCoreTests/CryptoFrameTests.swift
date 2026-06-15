import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Tests for the pairing crypto module
/// (`Sources/ControlCore/Crypto/`): key agreement, fingerprint rendering,
/// and the AES-256-GCM frame codec.
///
/// Asserts the canonical frame contract from docs/design/pairing.md §5.2
/// (handshake / fingerprint), §5.3 (HKDF derivation), §5.4 (per-frame
/// AEAD + AAD), and §5.11 (event-class byte).
@Suite("Pairing crypto frame")
struct CryptoFrameTests {

    // Two FIXED 32-byte X25519 private keys, so the derivation vector is
    // reproducible. (Random-looking but constant.)
    static let hostSecretBytes = Data((0..<32).map { UInt8(($0 * 7 + 3) & 0xff) })
    static let companionSecretBytes = Data((0..<32).map { UInt8(($0 * 5 + 11) & 0xff) })
    // A fixed 16-byte room id (the HKDF salt).
    static let roomIDBytes = Data((0..<16).map { UInt8(0xA0 + $0) })
    static let pairingID = "pair-01HZX5RZK53SP9SK20J3XZ7H6S"

    static func hostSecret() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostSecretBytes)
    }
    static func companionSecret() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: companionSecretBytes)
    }

    // MARK: - Fixed-vector K_pair derivation (both sides agree)

    @Test
    func fixedVectorBothSidesDeriveIdenticalKey() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()

        // Host derives from (host_secret, companion_public).
        let kHost = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host,
            peerPublic: companion.publicKey,
            roomIDBytes: Self.roomIDBytes
        )
        // Companion derives from (companion_secret, host_public).
        let kCompanion = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: companion,
            peerPublic: host.publicKey,
            roomIDBytes: Self.roomIDBytes
        )

        let hostKeyData = kHost.withUnsafeBytes { Data($0) }
        let companionKeyData = kCompanion.withUnsafeBytes { Data($0) }
        #expect(hostKeyData == companionKeyData)
        // 256-bit key.
        #expect(hostKeyData.count == 32)
    }

    @Test
    func keyDerivationIsDeterministicAcrossCalls() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()
        let k1 = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: Self.roomIDBytes
        )
        let k2 = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: Self.roomIDBytes
        )
        #expect(k1.withUnsafeBytes { Data($0) } == k2.withUnsafeBytes { Data($0) })
    }

    @Test
    func differentRoomIDDerivesDifferentKey() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()
        let k1 = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: Self.roomIDBytes
        )
        let otherRoom = Data((0..<16).map { UInt8(0x10 + $0) })
        let k2 = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: otherRoom
        )
        // The salt changes the derived key (§5.3: salt = room_id).
        #expect(k1.withUnsafeBytes { Data($0) } != k2.withUnsafeBytes { Data($0) })
    }

    @Test
    func rejectsBadRoomIDLength() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()
        #expect(throws: PairingKeyAgreement.CryptoError.self) {
            _ = try PairingKeyAgreement.deriveSharedKey(
                ownSecret: host,
                peerPublic: companion.publicKey,
                roomIDBytes: Data(repeating: 0, count: 15)  // not 16
            )
        }
    }

    @Test
    func roomIDBytesAreRawUUIDNotHexString() {
        // The salt must be the 16 raw UUID bytes, not the 36-char string.
        let uuid = UUID(uuidString: "A0A1A2A3-A4A5-A6A7-A8A9-AAABACADAEAF")!
        let bytes = PairingKeyAgreement.roomIDBytes(uuid)
        #expect(bytes.count == 16)
        #expect(Array(bytes) == [
            0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
            0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF,
        ])
    }

    // MARK: - Fingerprint

    @Test
    func fingerprintMatchesOnBothSidesAndIsSixWords() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()
        let kHost = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: Self.roomIDBytes
        )
        let kCompanion = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: companion, peerPublic: host.publicKey, roomIDBytes: Self.roomIDBytes
        )
        let fpHost = PairingFingerprint.rendered(kPair: kHost, roomIDBytes: Self.roomIDBytes)
        let fpCompanion = PairingFingerprint.rendered(kPair: kCompanion, roomIDBytes: Self.roomIDBytes)
        #expect(fpHost == fpCompanion)
        #expect(PairingFingerprint.words(kPair: kHost, roomIDBytes: Self.roomIDBytes).count == 6)
        #expect(PairingFingerprint.bytes(kPair: kHost, roomIDBytes: Self.roomIDBytes).count == 6)
    }

    @Test
    func fingerprintBytesAreFirstSixOfSha256OfKeyAndRoom() throws {
        let host = try Self.hostSecret()
        let companion = try Self.companionSecret()
        let kPair = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: Self.roomIDBytes
        )
        // Recompute SHA256(K_pair || room_id)[0:6] independently.
        var input = Data()
        kPair.withUnsafeBytes { input.append(contentsOf: $0) }
        input.append(Self.roomIDBytes)
        let expected = Data(SHA256.hash(data: input).prefix(6))
        #expect(PairingFingerprint.bytes(kPair: kPair, roomIDBytes: Self.roomIDBytes) == expected)
    }

    // MARK: - Frame seal / open round-trip

    @Test
    func sealThenOpenRoundTrips() throws {
        let key = try Self.derivedKey()
        let plaintext = Data("approval decision: allow_once".utf8)
        let frame = try FrameCodec.seal(
            plaintext: plaintext,
            key: key,
            pairingID: Self.pairingID,
            seq: 42,
            direction: .companionToHost,
            eventClass: 0x21  // approval decision (§5.11)
        )
        // Wire layout sanity: byte 0 is the event_class the Hub routes on.
        #expect(frame.first == 0x21)
        // bytes 1..8 are the big-endian seq.
        #expect(FrameCodec.bigEndianUInt64(frame[(frame.startIndex + 1)..<(frame.startIndex + 9)]) == 42)
        let header = try FrameCodec.readHeader(frame)
        #expect(header.eventClass == 0x21)
        #expect(header.seq == 42)

        let opened = try FrameCodec.open(
            frame: frame,
            key: key,
            pairingID: Self.pairingID,
            expectedDirection: .companionToHost
        )
        #expect(opened == plaintext)
    }

    @Test
    func freshNoncePerSeal() throws {
        let key = try Self.derivedKey()
        let plaintext = Data("same plaintext".utf8)
        let f1 = try FrameCodec.seal(
            plaintext: plaintext, key: key, pairingID: Self.pairingID,
            seq: 1, direction: .hostToCompanion, eventClass: 0x13
        )
        let f2 = try FrameCodec.seal(
            plaintext: plaintext, key: key, pairingID: Self.pairingID,
            seq: 1, direction: .hostToCompanion, eventClass: 0x13
        )
        // Same inputs but a fresh random nonce ⇒ different nonce bytes and
        // different ciphertext (no nonce reuse under one key, §5.4).
        let nonce1 = f1[(f1.startIndex + 9)..<(f1.startIndex + 21)]
        let nonce2 = f2[(f2.startIndex + 9)..<(f2.startIndex + 21)]
        #expect(nonce1 != nonce2)
        #expect(f1 != f2)
    }

    // MARK: - Tamper rejection

    @Test
    func tamperingASingleByteIsRejected() throws {
        let key = try Self.derivedKey()
        var frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key,
            pairingID: Self.pairingID,
            seq: 7,
            direction: .hostToCompanion,
            eventClass: 0x10
        )
        // Flip a bit in the ciphertext (just past the 21-byte header).
        let target = frame.startIndex + FrameCodec.headerByteCount
        frame[target] ^= 0x01
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: Self.pairingID,
                expectedDirection: .hostToCompanion
            )
        }
    }

    @Test
    func tamperingTheTagIsRejected() throws {
        let key = try Self.derivedKey()
        var frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key, pairingID: Self.pairingID,
            seq: 7, direction: .hostToCompanion, eventClass: 0x10
        )
        // Flip a bit in the trailing 16-byte tag.
        let last = frame.index(before: frame.endIndex)
        frame[last] ^= 0x80
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: Self.pairingID,
                expectedDirection: .hostToCompanion
            )
        }
    }

    // MARK: - AAD rejection: wrong direction, wrong seq, wrong pairing

    @Test
    func wrongDirectionAADIsRejected() throws {
        let key = try Self.derivedKey()
        let frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key, pairingID: Self.pairingID,
            seq: 7, direction: .hostToCompanion, eventClass: 0x10
        )
        // Opener expects the opposite direction ⇒ AAD mismatch ⇒ drop.
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: Self.pairingID,
                expectedDirection: .companionToHost
            )
        }
    }

    @Test
    func wrongSeqAADIsRejected() throws {
        let key = try Self.derivedKey()
        var frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key, pairingID: Self.pairingID,
            seq: 7, direction: .hostToCompanion, eventClass: 0x10
        )
        // Rewrite the seq bytes in the frame header. The opener rebuilds
        // AAD from the (now-mutated) frame seq, so the tag — computed over
        // the original seq — no longer matches ⇒ drop. This models a relay
        // trying to replay a frame under a different sequence number.
        let seqStart = frame.startIndex + 1
        for i in 0..<8 { frame[seqStart + i] = 0 }
        frame[seqStart + 7] = 9  // now seq = 9, not 7
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: Self.pairingID,
                expectedDirection: .hostToCompanion
            )
        }
    }

    @Test
    func wrongPairingIDAADIsRejected() throws {
        let key = try Self.derivedKey()
        let frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key, pairingID: Self.pairingID,
            seq: 7, direction: .hostToCompanion, eventClass: 0x10
        )
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: "some-other-pairing",
                expectedDirection: .hostToCompanion
            )
        }
    }

    @Test
    func rewrittenEventClassByteIsRejected() throws {
        // §5.11: a relay cannot rewrite the class byte. Byte 0 is in the
        // AAD, so flipping it on the wire breaks the tag.
        let key = try Self.derivedKey()
        var frame = try FrameCodec.seal(
            plaintext: Data("payload".utf8),
            key: key, pairingID: Self.pairingID,
            seq: 7, direction: .hostToCompanion, eventClass: 0x13
        )
        frame[frame.startIndex] = 0x14  // relay tries to relabel the class
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: frame, key: key, pairingID: Self.pairingID,
                expectedDirection: .hostToCompanion
            )
        }
    }

    @Test
    func shortFrameIsRejected() throws {
        let key = try Self.derivedKey()
        #expect(throws: FrameCodec.FrameError.self) {
            _ = try FrameCodec.open(
                frame: Data([0x10, 0x00]), key: key, pairingID: Self.pairingID,
                expectedDirection: .hostToCompanion
            )
        }
    }

    // MARK: - Helper

    private static func derivedKey() throws -> SymmetricKey {
        let host = try hostSecret()
        let companion = try companionSecret()
        return try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: roomIDBytes
        )
    }
}
