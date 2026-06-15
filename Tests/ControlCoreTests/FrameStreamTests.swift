import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Tests for the length-prefixed LAN framing
/// (`Sources/ControlCore/Transport/FrameStream.swift`).
///
/// The LAN leg (pairing.md §5.5 path 1) is a raw byte stream, so a frame can
/// arrive split across reads or coalesced with others. We assert:
///   - encode/decode round-trips a single frame,
///   - multiple frames in one feed all decode in order,
///   - a frame split byte-by-byte (even across the length prefix) reassembles,
///   - a real sealed FrameCodec frame survives the LAN delimiter unchanged
///     and still opens,
///   - a hostile/oversized or zero length prefix is rejected.
@Suite("LAN frame stream")
struct FrameStreamTests {

    // MARK: - Round-trip

    @Test
    func encodeDecodeSingleFrame() throws {
        let body = Data("hello frame".utf8)
        let wire = FrameStream.encode(body)
        // 4-byte prefix + body.
        #expect(wire.count == 4 + body.count)
        // Big-endian length prefix == body length.
        #expect(FrameStream.bigEndianUInt32(wire.prefix(4)) == UInt32(body.count))

        let decoder = FrameStream.Decoder()
        let frames = try decoder.feed(wire)
        #expect(frames == [body])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test
    func multipleFramesInOneFeed() throws {
        let a = Data("first".utf8)
        let b = Data("second".utf8)
        let c = Data([0x00, 0xFF, 0x10, 0x20])  // binary body
        var wire = Data()
        wire.append(FrameStream.encode(a))
        wire.append(FrameStream.encode(b))
        wire.append(FrameStream.encode(c))

        let decoder = FrameStream.Decoder()
        let frames = try decoder.feed(wire)
        #expect(frames == [a, b, c])
        #expect(decoder.bufferedByteCount == 0)
    }

    // MARK: - Partial / split feeds

    @Test
    func frameSplitByteByByteReassembles() throws {
        let body = Data("a slightly longer body so the split matters".utf8)
        let wire = FrameStream.encode(body)
        let decoder = FrameStream.Decoder()

        var collected: [Data] = []
        // Feed one byte at a time — including the 4 length-prefix bytes.
        for i in wire.indices {
            let out = try decoder.feed(wire[i..<(i + 1)])
            collected.append(contentsOf: out)
        }
        #expect(collected == [body])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test
    func splitAcrossLengthPrefixThenBody() throws {
        let body = Data((0..<200).map { UInt8($0 & 0xff) })
        let wire = FrameStream.encode(body)
        let decoder = FrameStream.Decoder()

        // Feed 2 bytes (half the prefix): nothing yet.
        #expect(try decoder.feed(wire[0..<2]).isEmpty)
        // Feed up to the middle of the body: still nothing (incomplete).
        #expect(try decoder.feed(wire[2..<100]).isEmpty)
        #expect(decoder.bufferedByteCount == 100)
        // Feed the rest: the whole frame appears.
        let out = try decoder.feed(wire[100...])
        #expect(out == [body])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test
    func coalescedFrameAndPartialNext() throws {
        let a = Data("complete".utf8)
        let b = Data("partial-too".utf8)
        let wireA = FrameStream.encode(a)
        let wireB = FrameStream.encode(b)

        let decoder = FrameStream.Decoder()
        // Feed all of A plus the first 3 bytes of B's frame.
        var firstChunk = wireA
        firstChunk.append(wireB[0..<3])
        let out1 = try decoder.feed(firstChunk)
        #expect(out1 == [a])
        #expect(decoder.bufferedByteCount == 3)
        // Feed the rest of B.
        let out2 = try decoder.feed(wireB[3...])
        #expect(out2 == [b])
        #expect(decoder.bufferedByteCount == 0)
    }

    // MARK: - Interop with a real sealed FrameCodec frame

    @Test
    func wrapsAndUnwrapsARealSealedFrame() throws {
        // Derive a real K_pair so the body is a genuine ciphertext frame.
        let hostSecretBytes = Data((0..<32).map { UInt8(($0 * 7 + 3) & 0xff) })
        let companionSecretBytes = Data((0..<32).map { UInt8(($0 * 5 + 11) & 0xff) })
        let host = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostSecretBytes)
        let companion = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: companionSecretBytes)
        let roomIDBytes = Data((0..<16).map { UInt8(0xA0 + $0) })
        let key = try PairingKeyAgreement.deriveSharedKey(
            ownSecret: host, peerPublic: companion.publicKey, roomIDBytes: roomIDBytes
        )
        let pairingID = "pair-LANTEST"

        let sealed = try FrameCodec.seal(
            plaintext: Data("approval decision: allow_once".utf8),
            key: key,
            pairingID: pairingID,
            seq: 7,
            direction: .companionToHost,
            eventClass: 0x21
        )

        // Wrap for the LAN stream, feed split in two, unwrap, then open.
        let wire = FrameStream.encode(sealed)
        let decoder = FrameStream.Decoder()
        let mid = wire.startIndex + wire.count / 2
        #expect(try decoder.feed(wire[wire.startIndex..<mid]).isEmpty)
        let frames = try decoder.feed(wire[mid...])
        #expect(frames.count == 1)

        // The unwrapped frame is byte-identical to the sealed frame and the
        // LAN layer added no plaintext exposure (it never touched the body).
        #expect(frames[0] == sealed)
        let opened = try FrameCodec.open(
            frame: frames[0],
            key: key,
            pairingID: pairingID,
            expectedDirection: .companionToHost
        )
        #expect(opened == Data("approval decision: allow_once".utf8))
    }

    // MARK: - Rejection of bad length prefixes

    @Test
    func oversizedLengthPrefixIsRejected() throws {
        let decoder = FrameStream.Decoder(maxFrameByteCount: 1024)
        // Declare a 2 MiB body — over the 1 KiB cap.
        var wire = FrameStream.bigEndianBytes(UInt32(2 * 1024 * 1024))
        wire.append(Data(repeating: 0, count: 10))
        #expect(throws: FrameStream.StreamError.self) {
            _ = try decoder.feed(wire)
        }
    }

    @Test
    func zeroLengthPrefixIsRejected() throws {
        let decoder = FrameStream.Decoder()
        let wire = FrameStream.bigEndianBytes(UInt32(0))  // declares an empty frame
        #expect(throws: FrameStream.StreamError.zeroLengthFrame) {
            _ = try decoder.feed(wire)
        }
    }

    // MARK: - Empty / no-op feeds are harmless

    @Test
    func emptyFeedYieldsNothing() throws {
        let decoder = FrameStream.Decoder()
        #expect(try decoder.feed(Data()).isEmpty)
        #expect(decoder.bufferedByteCount == 0)
    }
}
