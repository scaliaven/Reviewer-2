#if os(macOS)
import Foundation

/// Owns nudge *policy* + *throttle*, deliberately OFF `HostLANBridge`'s
/// seal/seq/outbox path so it cannot touch the serial-drain ordering the bridge
/// exists to protect. One coordinator per Pairing.
///
/// The bridge calls `consider(_:)` (via an unstructured `Task`, so the drain
/// never suspends on it — see `docs/design/notify-nudge.md` §4) when an event is
/// produced while no Companion is connected. The coordinator filters to the two
/// user-wakeable kinds, applies the §5.7 rate limit + a §5.5 ">10s disconnected"
/// debounce, and fires the notifier in a
/// **detached, error-swallowing** Task (invariant #1 fail-open).
public actor NudgeCoordinator {
    private let pairingID: String
    private let notifier: NudgeNotifier
    /// User-authored alias only (never a hostname / path); nil = content-free.
    private let label: String?
    private let now: @Sendable () -> Date

    // Rate limit mirrors the APNs contract: ≤1 / 30 s per Pairing
    // (`docs/design/pairing.md` §5.7; `relay/src/pairRoom.ts` WAKE_MIN_INTERVAL_MS).
    private static let minInterval: TimeInterval = 30
    // §5.5: "the APNs token is only used when the websocket has been disconnected
    // for more than 10 seconds" — approximated here without needing the Hub leg.
    private static let disconnectGrace: TimeInterval = 10
    private static let maxBackoffShift = 5      // 30 s · 2^5 = 16 min ceiling

    private var lastNudgeAt: Date?              // measured from last ATTEMPT (pairRoom.ts convention)
    private var consecutiveFailures = 0         // drives exponential backoff (reachable via recordResult)
    private var disconnectedSince: Date?        // set by noteCompanion; nil ⇒ connected/unknown

    public init(
        pairingID: String,
        notifier: NudgeNotifier,
        label: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.pairingID = pairingID
        self.notifier = notifier
        self.label = label
        self.now = now
    }

    /// The bridge reports Companion connectivity transitions here so the
    /// debounce can require ">grace seconds disconnected" before nudging.
    public func noteCompanion(connected: Bool, at t: Date? = nil) {
        if connected {
            disconnectedSince = nil
        } else if disconnectedSince == nil {
            disconnectedSince = t ?? now()     // keep the EARLIEST drop time
        }
    }

    /// True only for the two user-wakeable kinds (event_class `0x13`).
    /// Resolutions (`0x21`) and state updates (`0x10`/`0x14`) never wake the user.
    public static func isUserWakeable(_ event: ControlEvent) -> Bool {
        switch event {
        case .approvalRequested, .choiceRequested: return true
        default: return false
        }
    }

    /// Filter → debounce → throttle → coalesce → fire (fire-and-forget).
    /// Non-throwing; the caller does NOT await network I/O on the drain task.
    public func consider(_ event: ControlEvent) {
        guard Self.isUserWakeable(event) else { return }
        let t = now()

        // §5.5 debounce: if we know we dropped recently, wait out the grace
        // window so a transient blip / brief backgrounding doesn't buzz.
        if let since = disconnectedSince, t.timeIntervalSince(since) < Self.disconnectGrace {
            return
        }

        // §5.7 rate limit: ≤1 / 30 s per Pairing, the window growing by
        // 2^consecutiveFailures on consecutive delivery failures. A flat
        // per-Pairing cap (no per-session bookkeeping) — matching the relay's
        // actual behavior — so a stuck session emitting idempotent
        // `approval_requested` refreshes still buzzes at most once per window.
        if let last = lastNudgeAt {
            let window = Self.minInterval * pow(2, Double(consecutiveFailures))
            if t.timeIntervalSince(last) < window { return }
        }

        lastNudgeAt = t
        let signal = NudgeSignal(
            pairingID: pairingID,
            eventClass: ControlEventClass.eventClass(for: event),   // 0x13
            label: label)

        // Detached + non-throwing: keeps the serial drain ordering intact and
        // honors fail-open. The 2xx hint feeds backoff WITHOUT logging the URL.
        Task.detached { [weak self, notifier] in
            let ok = await notifier.nudge(signal)
            await self?.recordResult(ok: ok)
        }
    }

    /// Backoff feedback from the detached POST. `ok` is a 2xx hint only — it
    /// never carries the bearer-secret endpoint.
    public func recordResult(ok: Bool) {
        consecutiveFailures = ok ? 0 : min(consecutiveFailures + 1, Self.maxBackoffShift)
    }
}
#endif
