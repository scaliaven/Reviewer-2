import Foundation

/// Encodes / decodes `HookEnvelope` values to and from the NDJSON
/// representation defined in docs/design/protocol.md §5.2. Every
/// `encode(_:)` result is one JSON object followed by a trailing `\n`
/// so callers can concatenate frames straight onto a stream.
///
/// Implements the wire codec called out in
/// docs/design/protocol.md §5.2 (RFC 3339 timestamps with millisecond
/// precision and `Z` suffix; snake_case keys; one envelope per line).
public enum HookCodec {
    /// JSON encoder configured to match the on-wire shape (snake_case
    /// keys, RFC-3339 timestamps with millisecond precision).
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        // Each Codable type in ControlCore declares its own explicit
        // snake_case CodingKeys; we do *not* use
        // `keyEncodingStrategy = .convertToSnakeCase`, because that
        // strategy's reverse (`convertFromSnakeCase`) maps `session_id`
        // back to `sessionId` (lowercase `d`) and would collide with
        // the canonical Swift property name `sessionID`.
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.dateEncodingStrategy = .custom { @Sendable date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(HookCodec.encodeRFC3339(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// JSON decoder configured to match the on-wire shape. Tolerates
    /// both `…Z` and `…+00:00` zone forms, with or without fractional
    /// seconds.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.dateDecodingStrategy = .custom { @Sendable decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = HookCodec.decodeRFC3339(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Timestamp \(raw) is not RFC-3339"
                )
            }
            return date
        }
        return decoder
    }

    /// Encodes one envelope as `<json>\n`.
    public static func encode(_ envelope: HookEnvelope) throws -> Data {
        var data = try makeEncoder().encode(envelope)
        data.append(0x0A) // '\n'
        return data
    }

    /// Decodes one NDJSON line (with or without a trailing newline).
    public static func decode(_ line: Data) throws -> HookEnvelope {
        // Strip a single trailing newline so callers can pass a sliced
        // stream buffer directly.
        var slice = line
        if slice.last == 0x0A { slice = slice.dropLast() }
        return try makeDecoder().decode(HookEnvelope.self, from: slice)
    }

    // MARK: - RFC-3339 millisecond date helpers

    /// `2026-05-31T18:42:11.412Z` — the exact shape shown in §5.2.
    /// `ISO8601DateFormatter` is thread-safe per Apple's documentation
    /// once the format options are fixed.
    private static let millisFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Fallback used when a decoded timestamp lacks the `.SSS`
    /// fractional component.
    private static let secondsFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Renders a `Date` as the §5.2 millisecond-precision RFC-3339 form.
    static func encodeRFC3339(_ date: Date) -> String {
        millisFormatter.string(from: date)
    }

    /// Parses an RFC-3339 string, accepting both millisecond and
    /// seconds-only fractional shapes.
    static func decodeRFC3339(_ raw: String) -> Date? {
        millisFormatter.date(from: raw) ?? secondsFormatter.date(from: raw)
    }
}
