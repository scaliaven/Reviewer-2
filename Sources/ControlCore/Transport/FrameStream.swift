import Foundation

/// Length-prefixed framing for the LAN byte-stream leg (docs/design/
/// pairing.md §5.5 path 1: "a TLS-over-TCP socket … the relay is bypassed
/// entirely").
///
/// The Hub websocket leg gets message boundaries for free (each WS message
/// is one frame). A raw TCP/TLS byte stream does not: reads can split a
/// frame across packets or coalesce several frames into one buffer. This
/// type re-imposes boundaries with the simplest scheme that works on a
/// stream:
///
/// ```
/// wire := length (4 bytes, big-endian, UInt32) || FrameCodec wire frame (length bytes)
/// ```
///
/// The body is an opaque `FrameCodec` frame (event_class ‖ seq ‖ nonce ‖
/// ct ‖ tag). This layer is purely a delimiter — it never inspects, opens,
/// or alters the sealed bytes, so it adds no plaintext exposure. The
/// 4-byte big-endian length matches the convention used everywhere else in
/// the wire contract (seq is 8-byte BE, the room salt is raw BE bytes).
public enum FrameStream {

    /// Bytes the length prefix occupies on the wire.
    public static let lengthPrefixByteCount = 4

    /// A hard ceiling on a single frame body so a corrupt or hostile length
    /// prefix cannot make the decoder allocate unbounded memory. A frame is
    /// one application message plus AEAD overhead; even a max-size blob
    /// preview (≤4 KB, pairing.md §5.12) is far below this. 16 MiB matches
    /// the relay's 8 MiB blob cap with headroom.
    public static let maxFrameByteCount = 16 * 1024 * 1024

    /// Errors raised while decoding a stream.
    public enum StreamError: Error, Equatable {
        /// A length prefix declared a body larger than `maxFrameByteCount`.
        /// The stream is unrecoverable (we cannot resync), so the caller
        /// must tear down the connection.
        case frameTooLarge(declared: Int, max: Int)
        /// A declared length of zero — there is no valid empty FrameCodec
        /// frame (the header alone is 21 bytes), so a 0 prefix means a
        /// desynced or hostile peer.
        case zeroLengthFrame
    }

    // MARK: - Encode

    /// Wraps one `FrameCodec` wire frame in its 4-byte big-endian length
    /// prefix, ready to write to the byte stream.
    ///
    /// - Parameter frame: a sealed `FrameCodec` frame (the output of
    ///   `FrameCodec.seal`). Treated as opaque bytes.
    /// - Returns: `length(4 BE) || frame`.
    public static func encode(_ frame: Data) -> Data {
        var out = Data(capacity: lengthPrefixByteCount + frame.count)
        out.append(bigEndianBytes(UInt32(frame.count)))
        out.append(frame)
        return out
    }

    // MARK: - Incremental decoder

    /// A stateful decoder that buffers partial reads and yields complete
    /// frames as they become available. Feed it whatever bytes a socket read
    /// returns — a partial frame, exactly one frame, several frames, or a
    /// frame split mid-length-prefix — and it returns the frames that are
    /// now fully present, retaining any trailing partial bytes for the next
    /// feed.
    ///
    /// Not thread-safe by itself: own it from a single read loop (the LAN
    /// transport adapter), or guard it with an actor. It is a value-free
    /// reference type so the caller can hold one per connection.
    public final class Decoder {

        /// Bytes received but not yet assembled into a complete frame.
        private var buffer = Data()
        private let maxFrameByteCount: Int

        public init(maxFrameByteCount: Int = FrameStream.maxFrameByteCount) {
            self.maxFrameByteCount = maxFrameByteCount
        }

        /// Bytes currently retained awaiting more input. Exposed for tests
        /// and for back-pressure accounting.
        public var bufferedByteCount: Int { buffer.count }

        /// Appends `chunk` to the internal buffer and returns every complete
        /// frame now decodable, in arrival order. Partial trailing bytes
        /// stay buffered for the next call.
        ///
        /// - Throws: `StreamError.frameTooLarge` / `.zeroLengthFrame` on a
        ///   bad length prefix. On a throw the buffer is left as-is; the
        ///   caller should drop the connection (the stream cannot resync).
        @discardableResult
        public func feed(_ chunk: Data) throws -> [Data] {
            buffer.append(chunk)
            return try drain()
        }

        /// Pulls all currently-complete frames out of the buffer.
        private func drain() throws -> [Data] {
            var frames: [Data] = []
            while true {
                // Need the full 4-byte prefix before we can know the length.
                guard buffer.count >= FrameStream.lengthPrefixByteCount else { break }

                let base = buffer.startIndex
                let declared = Int(FrameStream.bigEndianUInt32(
                    buffer[base..<(base + FrameStream.lengthPrefixByteCount)]
                ))

                if declared == 0 {
                    throw StreamError.zeroLengthFrame
                }
                if declared > maxFrameByteCount {
                    throw StreamError.frameTooLarge(declared: declared, max: maxFrameByteCount)
                }

                let total = FrameStream.lengthPrefixByteCount + declared
                // Whole frame not yet present — wait for more bytes.
                guard buffer.count >= total else { break }

                let bodyStart = base + FrameStream.lengthPrefixByteCount
                let bodyEnd = base + total
                // Copy out the body as a fresh, zero-based Data so callers
                // never see a slice with a non-zero startIndex.
                frames.append(Data(buffer[bodyStart..<bodyEnd]))

                // Drop the consumed bytes; keep the remainder for next time.
                buffer.removeSubrange(base..<bodyEnd)
            }
            return frames
        }
    }

    // MARK: - Byte helpers (mirror FrameCodec's BE conventions)

    static func bigEndianBytes(_ value: UInt32) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    static func bigEndianUInt32<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var value: UInt32 = 0
        for byte in bytes {
            value = (value << 8) | UInt32(byte)
        }
        return value
    }
}
