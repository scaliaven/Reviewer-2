import Foundation
import ControlCore

/// A scripted, in-process **Host peer** for the demo loopback. It stands in
/// for the Mac so the iPhone approve/deny round-trip runs on one device with
/// no relay and no network.
///
/// It owns a Host-side `FrameLink`; it can `emit` host-originated events as
/// Host→Companion frames (for the Companion to ingest), and on `receive`-ing a
/// Companion decision frame it applies the decision to its own mirror and
/// **echoes the resolved state back** — because the Host is the source of
/// truth, the Companion's mirror only clears a pending prompt once the Host
/// confirms (protocol invariant #2). The real Mac Host — its JSONL session
/// monitor feeding the reducer — replaces this type wholesale.
public struct LoopbackHost: Sendable {

    /// The Host end of the Pairing (its own mirror + outbound seq counter).
    public private(set) var host: FrameLink
    private var envelopeCounter: Int = 0

    public init(pairing: EstablishedPairing, ledger: SessionLedger = SessionLedger()) {
        self.host = FrameLink(pairing: pairing, ledger: ledger)
    }

    private mutating func nextEnvelopeID() -> String {
        envelopeCounter += 1
        return "host-\(envelopeCounter)"
    }

    /// Seals a host-originated `ControlEvent` as a Host→Companion frame.
    public mutating func emit(_ event: ControlEvent, at timestamp: Date) throws -> Data {
        try host.seal(event, at: timestamp, envelopeID: nextEnvelopeID())
    }

    /// Applies an inbound Companion frame to the host mirror and returns any
    /// follow-up frames to deliver back to the Companion. A resolved decision
    /// is echoed straight back so the Companion mirror converges; anything
    /// else produces no reply in the demo.
    public mutating func receive(_ frame: Data, at timestamp: Date) throws -> [Data] {
        let outcome = try host.ingest(frame)
        guard case let .applied(event) = outcome else { return [] }
        switch event {
        case .approvalResolved, .choiceResolved:
            return [try host.seal(event, at: timestamp, envelopeID: nextEnvelopeID())]
        default:
            return []
        }
    }
}
