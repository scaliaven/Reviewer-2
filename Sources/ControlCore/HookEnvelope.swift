import Foundation

/// The four discriminator values the envelope's `kind` field may carry.
///
/// Implements the envelope kinds named in
/// docs/design/protocol.md §5.2.
public enum EnvelopeKind: String, Codable, Sendable, Equatable, CaseIterable {
    case greeting
    case event
    case request
    case reply
}

/// Tagged-union payload of a `HookEnvelope`. Exactly one case is present
/// per envelope; the wire form flattens the case's payload under a
/// top-level key named for the kind (`greeting`/`event`/`request`/`reply`).
public enum EnvelopePayload: Sendable, Equatable {
    case greeting(HookGreeting)
    case event(ControlEvent)
    case request(HookRequest)
    case reply(HookReply)

    public var kind: EnvelopeKind {
        switch self {
        case .greeting: return .greeting
        case .event: return .event
        case .request: return .request
        case .reply: return .reply
        }
    }
}

/// The NDJSON envelope every control-tower transport carries. One JSON
/// object per line; framing is `\n`.
///
/// Implements the envelope JSON shape in
/// docs/design/protocol.md §5.2 (five required top-level fields plus the
/// variant payload), including the `reply_to` correlation id for `reply`
/// envelopes.
public struct HookEnvelope: Sendable, Equatable {
    /// Current wire schema major version. Bumped only on
    /// envelope-shape-breaking changes per §5.2 / §6 item 6.
    public static let currentSchemaVersion: Int = 1

    public var v: Int
    public var kind: EnvelopeKind
    public var id: String
    public var ts: Date
    public var host: String?
    public var replyTo: String?
    public var payload: EnvelopePayload

    public init(
        v: Int = HookEnvelope.currentSchemaVersion,
        kind: EnvelopeKind,
        id: String,
        ts: Date,
        host: String? = nil,
        replyTo: String? = nil,
        payload: EnvelopePayload
    ) {
        precondition(kind == payload.kind, "kind/payload mismatch")
        self.v = v
        self.kind = kind
        self.id = id
        self.ts = ts
        self.host = host
        self.replyTo = replyTo
        self.payload = payload
    }
}

// MARK: - Codable

extension HookEnvelope: Codable {
    private enum CodingKeys: String, CodingKey {
        case v
        case kind
        case id
        case ts
        case host
        // The `reply_to` key uses an explicit snake_case literal so that
        // even with `keyEncodingStrategy = .useDefaultKeys` the wire shape
        // matches §5.2.
        case replyTo = "reply_to"
        case greeting
        case event
        case request
        case reply
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let v = try container.decode(Int.self, forKey: .v)
        // §5.2: "The relay refuses unknown majors." v1 is the only major
        // this build understands.
        guard v == HookEnvelope.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .v,
                in: container,
                debugDescription:
                    "Unsupported envelope schema version \(v); expected \(HookEnvelope.currentSchemaVersion)"
            )
        }
        let kind = try container.decode(EnvelopeKind.self, forKey: .kind)
        let id = try container.decode(String.self, forKey: .id)
        let ts = try container.decode(Date.self, forKey: .ts)
        let host = try container.decodeIfPresent(String.self, forKey: .host)
        let replyTo = try container.decodeIfPresent(String.self, forKey: .replyTo)

        let payload: EnvelopePayload
        switch kind {
        case .greeting:
            payload = .greeting(try container.decode(HookGreeting.self, forKey: .greeting))
        case .event:
            payload = .event(try container.decode(ControlEvent.self, forKey: .event))
        case .request:
            payload = .request(try container.decode(HookRequest.self, forKey: .request))
        case .reply:
            payload = .reply(try container.decode(HookReply.self, forKey: .reply))
        }

        self.init(
            v: v,
            kind: kind,
            id: id,
            ts: ts,
            host: host,
            replyTo: replyTo,
            payload: payload
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        try container.encode(ts, forKey: .ts)
        try container.encodeIfPresent(host, forKey: .host)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        switch payload {
        case .greeting(let g): try container.encode(g, forKey: .greeting)
        case .event(let e): try container.encode(e, forKey: .event)
        case .request(let r): try container.encode(r, forKey: .request)
        case .reply(let r): try container.encode(r, forKey: .reply)
        }
    }
}
