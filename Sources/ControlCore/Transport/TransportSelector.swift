import Foundation

/// Pure selection state machine for the Bridge transport priority order
/// (docs/design/pairing.md §5.5).
///
/// The Host attempts transports in a fixed priority and uses whichever is
/// available:
///
///   1. **LAN direct via Bonjour** — fastest; relay bypassed entirely.
///   2. **Hub websocket** — always-on; works regardless of topology.
///   3. **APNs wake-up** — last resort when the Companion has no live
///      websocket and there is an undelivered event.
///
/// This type owns NO sockets, timers, or I/O. It is a deterministic
/// `(state, event) -> state` reducer plus a `chosenTransport` projection,
/// exactly so the real Bonjour / websocket / APNs adapters can be thin and
/// the selection rules can be exhaustively unit-tested. The rules it
/// encodes verbatim from §5.5:
///
///   - "If LAN is healthy, frames go LAN-only and the Hub websocket is kept
///     idle as standby."
///   - "If LAN drops mid-session, frames fail over to the Hub websocket
///     within one heartbeat (3 s)." We model the heartbeat as an explicit
///     `event`, so "within one heartbeat" means failover happens on the
///     very next `lanLost` event — no wall-clock here.
///   - "The Companion's APNs token is only used when the websocket has been
///     disconnected for more than 10 seconds AND there is an undelivered
///     event." The ≥10s gate is fed as elapsed-time on the relevant event;
///     this type compares against the threshold but never reads a clock.
public struct TransportSelector: Sendable, Equatable {

    // MARK: - Transports

    /// The three legs in priority order (§5.5). `Comparable` by priority so
    /// "the best currently-available leg" is a simple `min`.
    public enum Transport: String, Sendable, Equatable, CaseIterable, Comparable {
        case lan        // 1 — Bonjour LAN direct
        case hub        // 2 — Hub websocket
        case apns       // 3 — APNs wake-up

        /// Lower rank = higher priority (lan < hub < apns).
        public var priorityRank: Int {
            switch self {
            case .lan: return 1
            case .hub: return 2
            case .apns: return 3
            }
        }

        public static func < (lhs: Transport, rhs: Transport) -> Bool {
            lhs.priorityRank < rhs.priorityRank
        }
    }

    /// Liveness of one leg.
    public enum LegState: String, Sendable, Equatable {
        /// Up and usable.
        case up
        /// Known down / not yet established.
        case down
    }

    // MARK: - The ≥10s-before-APNs rule (§5.5)

    /// The minimum websocket-down duration before APNs may be used
    /// (§5.5: "more than 10 seconds"). Expressed as a `Duration` so callers
    /// pass elapsed time, not a clock.
    public static let apnsDisconnectThreshold: Duration = .seconds(10)

    // MARK: - State

    /// Whether the LAN (Bonjour) leg is up.
    public private(set) var lan: LegState
    /// Whether the Hub websocket leg is up.
    public private(set) var hub: LegState
    /// Whether the Companion has a registered APNs token (APNs is only a
    /// candidate when it does).
    public private(set) var apnsTokenRegistered: Bool
    /// Whether there is an event the user needs to see *now* but which has
    /// not been delivered over a live leg. The APNs wake-up is gated on this
    /// (§5.5 path 3).
    public private(set) var hasUndeliveredEvent: Bool
    /// How long the Hub websocket has been continuously down. `.zero` while
    /// it is up. Compared against `apnsDisconnectThreshold` to gate APNs.
    public private(set) var hubDownFor: Duration

    public init(
        lan: LegState = .down,
        hub: LegState = .down,
        apnsTokenRegistered: Bool = false,
        hasUndeliveredEvent: Bool = false,
        hubDownFor: Duration = .zero
    ) {
        self.lan = lan
        self.hub = hub
        self.apnsTokenRegistered = apnsTokenRegistered
        self.hasUndeliveredEvent = hasUndeliveredEvent
        self.hubDownFor = hubDownFor
    }

    // MARK: - Events

    /// Inputs that move the selector. Each is something the adapters observe
    /// (a leg came up / went down, a heartbeat ticked, an event queued) and
    /// hand to the pure reducer.
    public enum Event: Sendable, Equatable {
        /// Bonjour found the peer and the LAN socket is established.
        case lanEstablished
        /// The LAN socket dropped mid-session (§5.5 failover trigger).
        case lanLost
        /// The Hub websocket connected (or reconnected).
        case hubConnected
        /// The Hub websocket disconnected.
        case hubDisconnected
        /// A heartbeat tick advanced; `elapsed` is the time since the
        /// previous tick. While the Hub is down this accrues into
        /// `hubDownFor`; while it is up `hubDownFor` is held at `.zero`.
        /// (§5.5 models failover "within one heartbeat" — the heartbeat is
        /// an explicit event, not a wall-clock read.)
        case heartbeat(elapsed: Duration)
        /// The Companion registered (or refreshed) its APNs device token.
        case apnsTokenRegistered
        /// The APNs token was rejected by the Hub; drop the candidate.
        case apnsTokenInvalidated
        /// An event the user must see was queued with no live leg to carry
        /// it (arms the APNs wake-up, subject to the ≥10s gate).
        case eventQueued
        /// The pending event was delivered (over any live leg); disarms APNs.
        case eventDelivered
    }

    // MARK: - Reducer

    /// Applies one event, returning the next selector value. Pure: no I/O,
    /// no clock, total over the event set.
    public func applying(_ event: Event) -> TransportSelector {
        var next = self
        switch event {
        case .lanEstablished:
            next.lan = .up
        case .lanLost:
            next.lan = .down
        case .hubConnected:
            next.hub = .up
            next.hubDownFor = .zero            // reset the disconnect timer
        case .hubDisconnected:
            next.hub = .down
            // hubDownFor starts accruing from the next heartbeat tick.
        case let .heartbeat(elapsed):
            if next.hub == .down {
                next.hubDownFor = next.hubDownFor + elapsed
            } else {
                next.hubDownFor = .zero
            }
        case .apnsTokenRegistered:
            next.apnsTokenRegistered = true
        case .apnsTokenInvalidated:
            next.apnsTokenRegistered = false
        case .eventQueued:
            next.hasUndeliveredEvent = true
        case .eventDelivered:
            next.hasUndeliveredEvent = false
        }
        return next
    }

    /// Folds a sequence of events from `self`.
    public func applying<S: Sequence>(_ events: S) -> TransportSelector where S.Element == Event {
        events.reduce(self) { $0.applying($1) }
    }

    // MARK: - Projection: which transport carries frames now

    /// The transport the Host should send the *next* application frame over,
    /// or `nil` when nothing is usable (LAN down, Hub down, APNs not yet
    /// eligible). This is the pure projection §5.5 describes:
    ///
    ///   - LAN up                                   → `.lan` (relay bypassed)
    ///   - LAN down, Hub up                         → `.hub`
    ///   - both down, APNs eligible (token + an
    ///     undelivered event + Hub down ≥ 10 s)     → `.apns` (wake only)
    ///   - otherwise                                → `nil`
    ///
    /// APNs is a *wake* leg, not a data leg: a `.apns` result means "send a
    /// silent push so the Companion opens a websocket and pulls the backlog"
    /// (§5.5 path 3), never "send frame bytes over APNs".
    public var chosenTransport: Transport? {
        if lan == .up { return .lan }
        if hub == .up { return .hub }
        if isAPNSEligible { return .apns }
        return nil
    }

    /// Whether the APNs wake-up is currently permitted (§5.5): a token is
    /// registered, there is an undelivered event, the Hub websocket is down,
    /// and it has been down for at least the 10-second threshold.
    public var isAPNSEligible: Bool {
        apnsTokenRegistered
            && hasUndeliveredEvent
            && hub == .down
            && lan == .down
            && hubDownFor >= Self.apnsDisconnectThreshold
    }

    /// True while the Hub websocket is acting as the idle standby behind a
    /// healthy LAN leg (§5.5: "the Hub websocket is kept idle as standby").
    /// Useful to surface to the UI/telemetry; it does not affect routing.
    public var hubIsStandby: Bool {
        lan == .up && hub == .up
    }
}
