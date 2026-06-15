#if os(macOS)
import Foundation

/// The content-free wake signal handed to a `NudgeNotifier`.
///
/// Carries **only** routing metadata — never prompt text, transcript, model
/// output, tool args, file paths, or the raw `SessionIdentity` (which can hold a
/// machine hostname or a `$HOME` transcript path). This is invariant #4 made
/// structural: a third-party push sink sits *outside* even the relay's
/// privilege, so the nudge stays at or below the relay's information ceiling —
/// the 1-byte `event_class` plus a routing tag (`docs/design/pairing.md` §5.4,
/// §5.5 path 3 "no payload secrets"). The real, E2E-encrypted approval content
/// is pulled by the Companion over the normal channel *after* the human opens
/// the app; the nudge is purely a "go look" wake.
public struct NudgeSignal: Sendable, Equatable {
    /// Per-Pairing routing tag (a UUID — the same value the relay is allowed to
    /// see). Not personally identifying.
    public let pairingID: String

    /// The attention class — always `0x13`
    /// (`ControlEventClass.attentionRequested`) for a nudge.
    public let eventClass: UInt8

    /// Optional, **user-authored** label (e.g. "work laptop"). Defaults to nil
    /// (content-free). It is NEVER derived from `SessionIdentity.host` or
    /// `agentLocalID` — those can leak a real hostname or a filesystem path.
    public let label: String?

    public init(pairingID: String, eventClass: UInt8, label: String?) {
        self.pairingID = pairingID
        self.eventClass = eventClass
        self.label = label
    }

    /// The single generic, plaintext-free body line. It parallels the APNs path's
    /// own generic alert body (`"control-tower needs your input"`,
    /// `relay/src/apns.ts`) under the same "no payload secrets" rule
    /// (`docs/design/pairing.md` §5.5 path 3) — distinct app-vs-system wording.
    public var body: String { "Reviewer 2 needs your input" }
}

/// A sink that buzzes the **user** (not the app): an out-of-plane, content-free
/// side channel used only when no Companion is connected.
///
/// Fire-and-forget and fail-open by contract: `nudge(_:)` MUST NOT throw and
/// MUST swallow every transport error (invariant #1 — we monitor, never gate).
/// It returns a delivery hint (`true` ≈ a 2xx) used *only* to drive the
/// coordinator's exponential backoff (`docs/design/pairing.md` §5.7); the hint
/// must never carry — or cause the logging of — the bearer-secret endpoint.
public protocol NudgeNotifier: Sendable {
    /// Returns `true` on an apparent success (HTTP 2xx), `false` otherwise.
    @discardableResult
    func nudge(_ signal: NudgeSignal) async -> Bool
}
#endif
