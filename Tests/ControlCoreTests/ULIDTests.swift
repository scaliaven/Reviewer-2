import Foundation
import Testing
@testable import ControlCore

/// Coverage for the ULID generator used for envelope IDs (§5.2) and
/// adapter-minted session IDs (§5.6).
@Suite("ULID")
struct ULIDTests {

    /// Crockford base32 — no I, L, O, U.
    private static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    @Test
    func encodesTo26CharString() {
        let ulid = ULID.generate()
        #expect(ulid.count == 26)
    }

    @Test
    func usesCrockfordAlphabetOnly() {
        let ulid = ULID.generate()
        for char in ulid {
            #expect(ULIDTests.alphabet.contains(char), "Char \(char) not in Crockford alphabet")
        }
    }

    @Test
    func twoULIDsOneMillisecondApartSortLexicographically() {
        // Force determinism by feeding the encoder explicit timestamps;
        // randomness tail is irrelevant since the timestamp prefix
        // dominates the lexicographic order.
        let earlier = ULID.encode(timestampMs: 1_000, randomness: Array(repeating: 0xFF, count: 10))
        let later = ULID.encode(timestampMs: 1_001, randomness: Array(repeating: 0x00, count: 10))
        #expect(earlier < later)
    }

    @Test
    func twoGeneratedULIDsFromIncreasingTimeSort() {
        let a = ULID.generate(now: Date(timeIntervalSince1970: 100.000))
        let b = ULID.generate(now: Date(timeIntervalSince1970: 100.001))
        #expect(a < b)
    }

    @Test
    func encodeIsDeterministicForFixedInputs() {
        let bytes = Array<UInt8>(repeating: 0, count: 10)
        let a = ULID.encode(timestampMs: 0, randomness: bytes)
        let b = ULID.encode(timestampMs: 0, randomness: bytes)
        #expect(a == b)
        #expect(a == String(repeating: "0", count: 26))
    }

    @Test
    func encodeMasksTimestampToLow48Bits() {
        // Setting the highest bit beyond 48 should not affect output.
        let bytes = Array<UInt8>(repeating: 0, count: 10)
        let low = ULID.encode(timestampMs: 0, randomness: bytes)
        let high = ULID.encode(timestampMs: UInt64(1) << 49, randomness: bytes)
        #expect(low == high)
    }
}
