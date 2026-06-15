import Foundation
import Testing
@testable import ControlCore

/// Tests for the transport selection state machine
/// (`Sources/ControlCore/Transport/TransportSelector.swift`).
///
/// Asserts the priority order and the two timing rules from
/// docs/design/pairing.md §5.5:
///   - priority LAN > Hub > APNs,
///   - failover to Hub on the next `lanLost` event ("within one heartbeat"),
///   - APNs only after the Hub has been down ≥10s AND an undelivered event
///     exists AND a token is registered.
@Suite("Transport selector")
struct TransportSelectorTests {

    typealias T = TransportSelector

    // MARK: - Priority order

    @Test
    func lanWinsWhenUp() {
        let s = T(lan: .up, hub: .up)
        // LAN beats an also-up Hub (Hub is idle standby).
        #expect(s.chosenTransport == .lan)
        #expect(s.hubIsStandby == true)
    }

    @Test
    func hubChosenWhenLanDownHubUp() {
        let s = T(lan: .down, hub: .up)
        #expect(s.chosenTransport == .hub)
        #expect(s.hubIsStandby == false)
    }

    @Test
    func nothingChosenWhenAllDownAndApnsNotEligible() {
        let s = T(lan: .down, hub: .down)
        #expect(s.chosenTransport == nil)
        #expect(s.isAPNSEligible == false)
    }

    // MARK: - LAN failover within one heartbeat (§5.5)

    @Test
    func lanLostFailsOverToHubImmediately() {
        // LAN healthy, Hub up as standby → frames on LAN.
        var s = T()
            .applying(.hubConnected)
            .applying(.lanEstablished)
        #expect(s.chosenTransport == .lan)

        // LAN drops mid-session: the very next event flips routing to Hub —
        // "within one heartbeat" = on the next event, no clock involved.
        s = s.applying(.lanLost)
        #expect(s.chosenTransport == .hub)
    }

    @Test
    func lanReestablishedReclaimsPriority() {
        var s = T(lan: .down, hub: .up)
        #expect(s.chosenTransport == .hub)
        s = s.applying(.lanEstablished)
        #expect(s.chosenTransport == .lan)
    }

    // MARK: - APNs ≥10s-disconnect gate (§5.5)

    @Test
    func apnsNotEligibleBeforeTenSeconds() {
        // Token + undelivered event + Hub down, but only 9s elapsed.
        let s = T()
            .applying(.apnsTokenRegistered)
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(9)))
        #expect(s.hubDownFor == .seconds(9))
        #expect(s.isAPNSEligible == false)
        #expect(s.chosenTransport == nil)
    }

    @Test
    func apnsEligibleAtTenSeconds() {
        // Cross the threshold via two heartbeats (3s + 7s = 10s).
        let s = T()
            .applying(.apnsTokenRegistered)
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(3)))
            .applying(.heartbeat(elapsed: .seconds(7)))
        #expect(s.hubDownFor == .seconds(10))
        #expect(s.isAPNSEligible == true)
        #expect(s.chosenTransport == .apns)
    }

    @Test
    func apnsNotEligibleWithoutUndeliveredEvent() {
        let s = T()
            .applying(.apnsTokenRegistered)
            .applying(.hubDisconnected)
            .applying(.heartbeat(elapsed: .seconds(30)))   // long disconnect
        // No queued event → no reason to wake.
        #expect(s.isAPNSEligible == false)
        #expect(s.chosenTransport == nil)
    }

    @Test
    func apnsNotEligibleWithoutRegisteredToken() {
        let s = T()
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(30)))
        #expect(s.isAPNSEligible == false)
    }

    @Test
    func apnsNotChosenWhileLanUp() {
        // Even with everything else satisfied, a live LAN leg means we never
        // fall to APNs — APNs is bottom priority.
        let s = T()
            .applying(.apnsTokenRegistered)
            .applying(.lanEstablished)
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(30)))
        #expect(s.isAPNSEligible == false)  // gate requires lan == .down
        #expect(s.chosenTransport == .lan)
    }

    // MARK: - Disconnect timer reset / event clearing

    @Test
    func hubReconnectResetsDisconnectTimer() {
        var s = T()
            .applying(.hubDisconnected)
            .applying(.heartbeat(elapsed: .seconds(20)))
        #expect(s.hubDownFor == .seconds(20))
        s = s.applying(.hubConnected)
        #expect(s.hubDownFor == .zero)
        // A heartbeat while up keeps it at zero.
        s = s.applying(.heartbeat(elapsed: .seconds(5)))
        #expect(s.hubDownFor == .zero)
    }

    @Test
    func deliveringEventDisarmsApns() {
        var s = T()
            .applying(.apnsTokenRegistered)
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(15)))
        #expect(s.isAPNSEligible == true)
        s = s.applying(.eventDelivered)
        #expect(s.isAPNSEligible == false)
    }

    @Test
    func invalidatedTokenDisarmsApns() {
        var s = T()
            .applying(.apnsTokenRegistered)
            .applying(.hubDisconnected)
            .applying(.eventQueued)
            .applying(.heartbeat(elapsed: .seconds(15)))
        #expect(s.isAPNSEligible == true)
        s = s.applying(.apnsTokenInvalidated)
        #expect(s.isAPNSEligible == false)
    }

    // MARK: - Transition table: an explicit (start, event) -> chosen grid

    @Test
    func transitionTableMatchesPriorityRules() {
        // (lan, hub, event) -> expected chosenTransport after applying it.
        struct Row {
            let start: T
            let event: T.Event
            let expected: T.Transport?
        }
        let rows: [Row] = [
            // From all-down, a LAN coming up selects LAN.
            Row(start: T(lan: .down, hub: .down), event: .lanEstablished, expected: .lan),
            // From all-down, a Hub coming up selects Hub.
            Row(start: T(lan: .down, hub: .down), event: .hubConnected, expected: .hub),
            // LAN up, Hub up, losing LAN -> Hub.
            Row(start: T(lan: .up, hub: .up), event: .lanLost, expected: .hub),
            // Hub up, losing Hub with nothing else -> nil.
            Row(start: T(lan: .down, hub: .up), event: .hubDisconnected, expected: nil),
            // LAN up, losing Hub standby -> still LAN.
            Row(start: T(lan: .up, hub: .up), event: .hubDisconnected, expected: .lan),
        ]
        for (i, row) in rows.enumerated() {
            let next = row.start.applying(row.event)
            #expect(next.chosenTransport == row.expected, "row \(i) mismatch")
        }
    }

    // MARK: - Reducer purity: applying the same events is deterministic

    @Test
    func reducerIsDeterministic() {
        let events: [T.Event] = [
            .hubConnected, .lanEstablished, .lanLost,
            .eventQueued, .hubDisconnected, .heartbeat(elapsed: .seconds(12)),
            .apnsTokenRegistered,
        ]
        let a = T().applying(events)
        let b = T().applying(events)
        #expect(a == b)
        #expect(a.chosenTransport == b.chosenTransport)
    }
}
