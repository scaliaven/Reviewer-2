import Foundation

/// Minimal self-contained ULID generator (Universally-Unique
/// Lexicographically-sortable IDentifier — 128-bit, 26-char Crockford
/// base32). Used for envelope IDs and adapter-minted session IDs per
/// docs/design/protocol.md §5.6.
///
/// Layout (per the ULID spec): 48-bit big-endian millisecond timestamp
/// rendered as 10 Crockford base32 chars, then 80 random bits rendered
/// as 16 Crockford base32 chars.
public enum ULID {
    /// Crockford base32 alphabet (no I, L, O, U).
    private static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Generates a new ULID string. The `now` parameter is injectable so
    /// callers in deterministic contexts (snapshot tests, replays) can
    /// pin time.
    public static func generate(now: Date = .now) -> String {
        let timestampMs = UInt64(max(0, now.timeIntervalSince1970 * 1000.0))
        var randomBytes = [UInt8](repeating: 0, count: 10)
        for i in 0..<randomBytes.count {
            randomBytes[i] = UInt8.random(in: 0...255)
        }
        return encode(timestampMs: timestampMs, randomness: randomBytes)
    }

    /// Encodes a ULID's components into the 26-character Crockford
    /// base32 representation. Internal so the test target can drive a
    /// deterministic input.
    static func encode(timestampMs: UInt64, randomness: [UInt8]) -> String {
        precondition(randomness.count == 10, "ULID randomness must be 10 bytes (80 bits)")

        var output = String()
        output.reserveCapacity(26)

        // ── Timestamp: 48 bits → 10 chars. Char 0 uses only 3 bits
        // (top), then each subsequent char is a 5-bit slice from MSB
        // toward LSB.
        let masked = timestampMs & 0x0000_FFFF_FFFF_FFFF // keep low 48 bits
        var shift: Int = 45
        // First char: bits 47..45 (top 3 bits of the 48), padded so the
        // base32 index is in 0..<8.
        output.append(alphabet[Int((masked >> 45) & 0x07)])
        shift -= 5
        for _ in 0..<9 {
            output.append(alphabet[Int((masked >> UInt64(shift)) & 0x1F)])
            shift -= 5
        }
        // shift is now -5 — timestamp consumed.

        // ── Randomness: 80 bits → 16 chars. Bit-cursor over the 10
        // bytes, MSB first.
        var bitBuffer: UInt32 = 0
        var bitsInBuffer: Int = 0
        var byteIndex = 0
        for _ in 0..<16 {
            while bitsInBuffer < 5 && byteIndex < randomness.count {
                bitBuffer = (bitBuffer << 8) | UInt32(randomness[byteIndex])
                bitsInBuffer += 8
                byteIndex += 1
            }
            let chunkShift = bitsInBuffer - 5
            let value = (bitBuffer >> UInt32(chunkShift)) & 0x1F
            output.append(alphabet[Int(value)])
            bitBuffer &= (UInt32(1) << UInt32(chunkShift)) - 1
            bitsInBuffer = chunkShift
        }

        return output
    }
}
