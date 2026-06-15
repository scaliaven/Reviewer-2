import Foundation

/// Which edition of the iPhone companion this build is.
///
/// The free/paid split is a single axis — **network reach** (see
/// `docs/free-vs-paid.md`): the free **"Reviewer 2 Free"** build is Wi-Fi/LAN
/// only; the paid **"Reviewer 2"** build adds the off-LAN Cloudflare-relay (Hub)
/// leg. There is no in-app paywall — the gate is *which app you installed*.
///
/// This is a plain value type (deliberately **not** wrapped in `#if os(iOS)`), so
/// the gating decision is unit-testable on macOS. The leak guard that matters
/// most — a free build must NEVER dial the relay, even from a persisted Hub URL —
/// is proven in `CompanionEditionTests`, not merely asserted by a hidden button.
public enum CompanionEdition: Sendable, Equatable {
    /// Paid "Reviewer 2": LAN + the off-LAN relay (Hub) leg.
    case full
    /// Free "Reviewer 2 Free": LAN/Wi-Fi only. The Hub/relay path is inert.
    case lanOnly

    /// Master capability gate: is the off-LAN relay (Hub) path available at all?
    public var offLANEnabled: Bool {
        switch self {
        case .full: return true
        case .lanOnly: return false
        }
    }

    /// May this build *initiate* relay (Hub) pairing? Free builds may not — the
    /// relay-pairing entry point refuses before any network call.
    public var allowsHubPairing: Bool { offLANEnabled }

    /// The Hub URL this build should actually dial, given a persisted value.
    ///
    /// **The core leak guard.** A free (`lanOnly`) build returns `nil`
    /// unconditionally — so even a non-empty, valid, or migrated-from-paid
    /// persisted Hub URL can never light the relay leg (`TransportManager` treats
    /// `nil` as "Hub leg stays dark" — invariant #5's enforcement point). A
    /// `full` build parses the persisted string and returns `nil` when empty or
    /// unparseable; there is **no** hardcoded relay fallback — an unparseable URL
    /// must never silently dial some default relay.
    public func effectiveHubURL(persistedHubURL: String) -> URL? {
        guard offLANEnabled else { return nil }
        let trimmed = persistedHubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }
}
