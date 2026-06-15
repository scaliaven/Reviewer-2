import Foundation
import Testing
@testable import ControlPhone

/// Proves the free/paid gate at the layer that matters most for "no leakage of
/// paid features into the free build": the pure decision logic in
/// `CompanionEdition`. The UI hiding and the `startHubPairing` refusal live in
/// iOS-only code that a macOS test can't exercise, so the *most security-relevant*
/// guard — a free build must NEVER produce a Hub URL to dial — is made a plain,
/// platform-agnostic value computation and pinned here.
///
/// See `docs/free-vs-paid.md` (split axis = network reach) and invariant #5.
@Suite("CompanionEdition — free/paid gate")
struct CompanionEditionTests {

    // MARK: - Capability flags

    @Test("paid (full) enables off-LAN; free (lanOnly) does not")
    func offLANEnabledFlag() {
        #expect(CompanionEdition.full.offLANEnabled == true)
        #expect(CompanionEdition.lanOnly.offLANEnabled == false)
    }

    @Test("only the paid build may initiate Hub (relay) pairing")
    func allowsHubPairingFlag() {
        #expect(CompanionEdition.full.allowsHubPairing == true)
        #expect(CompanionEdition.lanOnly.allowsHubPairing == false)
    }

    // MARK: - The core leak guard: effectiveHubURL

    @Test("free build returns nil for a VALID persisted relay URL (never dials)")
    func lanOnlyIgnoresValidPersistedHubURL() {
        let edition = CompanionEdition.lanOnly
        #expect(edition.effectiveHubURL(persistedHubURL: "https://relay.example.workers.dev") == nil)
        #expect(edition.effectiveHubURL(persistedHubURL: "https://hub.example.com") == nil)
    }

    @Test("free build returns nil for every representative persisted value")
    func lanOnlyNeverDialsAnything() {
        let edition = CompanionEdition.lanOnly
        // Including a value that would be a perfectly good URL for the paid build —
        // the point is the free build is blind to it regardless of shape.
        let persistedValues = [
            "",
            "   ",
            "https://relay.example.workers.dev",
            "http://192.168.1.5:8787",
            "wss://hub.example.com/room",
            "not a url",
            "relay.control-tower.app",
        ]
        for value in persistedValues {
            #expect(
                edition.effectiveHubURL(persistedHubURL: value) == nil,
                "lanOnly must never dial, but produced a URL for \(value.isEmpty ? "<empty>" : value)")
        }
    }

    @Test("free build returns nil for an empty persisted value")
    func lanOnlyEmptyIsNil() {
        #expect(CompanionEdition.lanOnly.effectiveHubURL(persistedHubURL: "") == nil)
    }

    // MARK: - The paid build still works (no regression)

    @Test("paid build dials a valid persisted relay URL")
    func fullDialsValidURL() {
        let url = CompanionEdition.full.effectiveHubURL(persistedHubURL: "https://relay.example.workers.dev")
        #expect(url == URL(string: "https://relay.example.workers.dev"))
    }

    @Test("paid build trims whitespace around a persisted URL")
    func fullTrimsWhitespace() {
        let url = CompanionEdition.full.effectiveHubURL(persistedHubURL: "  https://relay.example.workers.dev  ")
        #expect(url == URL(string: "https://relay.example.workers.dev"))
    }

    @Test("paid build stays dark on an empty persisted value (LAN pairing)")
    func fullEmptyIsNil() {
        #expect(CompanionEdition.full.effectiveHubURL(persistedHubURL: "") == nil)
        #expect(CompanionEdition.full.effectiveHubURL(persistedHubURL: "   ") == nil)
    }

    @Test("paid build never substitutes the old hardcoded relay fallback")
    func fullNoHardcodedFallback() {
        // The old restore path force-fell-back to relay.control-tower.app when a
        // persisted URL wouldn't parse — a surprising silent dial. The result for
        // any non-relay input must be nil or the parsed input, never that fallback.
        // (URL(string:) leniency varies by OS, so assert the robust property
        // rather than a specific parse failure.)
        let hardcodedOldFallback = URL(string: "https://relay.control-tower.app")
        for value in ["", "   ", "garbage", "ht!tp://nope"] {
            #expect(CompanionEdition.full.effectiveHubURL(persistedHubURL: value) != hardcodedOldFallback)
        }
    }
}
