import Foundation

/// Control frames (§5.7) that ride on the wire with `event_class = 0x01`
/// but are NOT `ControlEvent` payloads. They carry transport-level commands:
/// heartbeat keepalives, RESUME (since=N) requests, and RESET.
///
/// Unlike application frames (which carry `HookEnvelope` plaintext), control
/// frame plaintext is a single type byte followed by an optional payload.
public enum ControlFrame: Sendable, Equatable {

    /// Companion→Host: "send me every event with seq > since".
    /// The Mac should respond with one `event` frame per missed event,
    /// starting from `since + 1`, in sequence order.
    case resume(since: UInt64)

    /// Host→Companion: "here is the last event seq I have" — used to
    /// confirm the RESUME stream is complete.
    case resumeAck(lastSeq: UInt64)

    /// Bidirectional keepalive — no payload, no ack required.
    case heartbeat

    /// Companion→Host or Host→Companion: "reset our sequence counters
    /// and start fresh". Both sides set nextOutboundSeq = 0 and
    /// lastInboundSeq = nil after receiving this.
    case reset

    // MARK: - Encoding

    private static let typeResume: UInt8 = 0x10
    private static let typeResumeAck: UInt8 = 0x11
    private static let typeHeartbeat: UInt8 = 0x20
    private static let typeReset: UInt8 = 0x30

    /// Encodes the control frame to plaintext bytes (no sealing).
    /// The caller must wrap this in a `FrameCodec.seal` call with
    /// `eventClass = ControlEventClass.control`.
    public func encode() -> Data {
        var out = Data()
        switch self {
        case .resume(let since):
            out.append(Self.typeResume)
            out.append(Self.bigEndianBytes(since))
        case .resumeAck(let lastSeq):
            out.append(Self.typeResumeAck)
            out.append(Self.bigEndianBytes(lastSeq))
        case .heartbeat:
            out.append(Self.typeHeartbeat)
        case .reset:
            out.append(Self.typeReset)
        }
        return out
    }

    /// Decodes control frame plaintext. Returns `nil` if the type byte is
    /// unrecognized (the frame may be a future control type we don't know).
    public static func decode(_ data: Data) -> ControlFrame? {
        guard !data.isEmpty else { return nil }
        // Index relative to startIndex so a sliced Data (non-zero startIndex)
        // never traps — mirrors FrameCodec.readHeader / FrameStream.
        let base = data.startIndex
        let type = data[base]
        switch type {
        case Self.typeResume:
            guard data.count >= 9 else { return nil }
            let since = bigEndianUInt64(data[(base + 1)..<(base + 9)])
            return .resume(since: since)
        case Self.typeResumeAck:
            guard data.count >= 9 else { return nil }
            let lastSeq = bigEndianUInt64(data[(base + 1)..<(base + 9)])
            return .resumeAck(lastSeq: lastSeq)
        case Self.typeHeartbeat:
            return .heartbeat
        case Self.typeReset:
            return .reset
        default:
            return nil
        }
    }

    // MARK: - Byte helpers

    private static func bigEndianBytes(_ value: UInt64) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    private static func bigEndianUInt64<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var value: UInt64 = 0
        for byte in bytes {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }
}
