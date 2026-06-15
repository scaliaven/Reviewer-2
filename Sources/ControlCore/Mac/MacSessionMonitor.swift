#if os(macOS)
import Foundation

/// The Mac's live session state, advanced by incoming hook deliveries.
///
/// A thin value type around the one reducer (`SessionLedger`, invariant #3):
/// `ingest` maps a hook delivery to a `ControlEvent` (via `HookEventMapper`)
/// and applies it. It owns NO policy about *how* an approval is answered —
/// that decision (allow / deny / defer to the agent's own dialog) is the
/// caller's, supplied to `reply(for:directive:)`. The default the listener
/// uses is `.deferToAgent`, which is the true fail-open posture: we monitor,
/// we never silently gate (invariant #1). The iPhone (or a Mac UI) plugs in
/// as the real decider by handing back `.allow` / `.deny`.
public struct MacSessionMonitor: Sendable, Equatable {

    /// How a round-trip hook (`PermissionRequest`) is answered.
    public enum Directive: Sendable, Equatable {
        /// Approve the tool call this once.
        case allow
        /// Approve and switch the session to a mode that won't ask again for
        /// this class of call ("Allow & don't ask again"). Emits
        /// `updatedPermissions:[{type:"setMode", …}]` — the only documented
        /// "stop asking" mechanism the `PermissionRequest` hook exposes
        /// (docs/spec/hooks.md §4.3 Pattern 3). `mode` defaults to
        /// `acceptEdits`; `destination:"session"` does not persist past the
        /// session.
        case allowAlways(mode: String = "acceptEdits")
        /// Reject the tool call, with an optional reason fed back to Claude.
        case deny(reason: String?)
        /// Emit no decision — let Claude fall back to its own permission
        /// dialog. This is the fail-open default: the Mac monitored the
        /// request but did not override the agent's normal behaviour.
        case deferToAgent
    }

    /// The live ledger (the Mac's source of truth for sessions).
    public private(set) var ledger: SessionLedger

    public init(ledger: SessionLedger = SessionLedger()) {
        self.ledger = ledger
    }

    /// Maps `request` to a `ControlEvent` and applies it to the ledger,
    /// returning the event that was applied (or `nil` if the event isn't
    /// surfaced). Pure with respect to `now` (no clock read).
    @discardableResult
    public mutating func ingest(
        _ request: HookRequest,
        requestID: String,
        at now: Date
    ) -> ControlEvent? {
        guard let event = HookEventMapper.controlEvent(
            for: request, requestID: requestID, at: now)
        else { return nil }
        ledger.apply(event, at: now)
        return event
    }

    /// Applies a `ControlEvent` directly to the source-of-truth ledger.
    ///
    /// Used to fold in resolutions that did NOT originate as a local hook
    /// delivery: a companion `approval_resolved` / `choice_resolved` arriving
    /// over the LAN/relay, or the Mac user's own island tap (which the app
    /// turns into the same event so the phone's mirror converges — invariant
    /// #2/#3, one reducer, one event vocabulary). Pure w.r.t. `now` (§5.5).
    public mutating func apply(_ event: ControlEvent, at now: Date) {
        ledger.apply(event, at: now)
    }

    /// Evicts a single session from the live ledger (app-layer
    /// reflective-grace cleanup; see `SessionLedger.evict(_:)`). Distinct from
    /// `ingest` because eviction is not a hook delivery / `ControlEvent` — it's
    /// a Mac-local lifecycle sweep. Idempotent: evicting an absent id is a
    /// no-op.
    public mutating func evict(_ id: SessionIdentity) {
        ledger.evict(id)
    }

    /// Maps a companion `ApprovalOutcome` onto the hook `Directive` that
    /// answers the parked `PermissionRequest`. `resolvedElsewhere` carries no
    /// directive (the approval was already answered out of band), so it
    /// returns `nil` and the listener thread falls through to fail-open.
    public static func directive(for outcome: ApprovalOutcome, denyReason: String? = nil) -> Directive? {
        switch outcome {
        case .allowOnce: return .allow
        case .allowAlways: return .allowAlways()
        case .deny: return .deny(reason: denyReason)
        case .resolvedElsewhere: return nil
        }
    }

    /// Builds the `reply` payload for a round-trip hook from a `Directive`.
    ///
    /// The `agent_payload` carries a normalized decision body
    /// (`{"behavior": …}` or `{"directive": "defer"}`); the hook CLI shapes
    /// it into Claude's expected stdout (Pattern 2 for `PreToolUse`, Pattern 3
    /// for `PermissionRequest` — docs/spec/hooks.md §4). Keeping the wire
    /// payload normalized (not pre-shaped) matches the Python edge's
    /// `_shape_directive`, so both runtimes agree.
    public static func reply(for request: HookRequest, directive: Directive) -> HookReply {
        let body: JSONValue
        switch directive {
        case .allow:
            body = .object(["behavior": .string("allow")])
        case .allowAlways(let mode):
            // Approve + switch the session permission mode so this class of
            // call stops prompting (docs/spec/hooks.md §4.3 Pattern 3).
            body = .object([
                "behavior": .string("allow"),
                "updatedPermissions": .array([
                    .object([
                        "type": .string("setMode"),
                        "mode": .string(mode),
                        "destination": .string("session"),
                    ])
                ]),
            ])
        case .deny(let reason):
            var fields: [String: JSONValue] = ["behavior": .string("deny")]
            if let reason { fields["reason"] = .string(reason) }
            body = .object(fields)
        case .deferToAgent:
            body = .object(["directive": .string("defer")])
        }
        return HookReply(agent: request.agent, agentPayload: body)
    }
}
#endif
