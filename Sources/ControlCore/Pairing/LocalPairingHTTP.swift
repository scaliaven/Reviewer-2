import Foundation

/// The in-process `PairingHTTP` adapter for the relay-free LAN path
/// (docs/design/pairing.md §5; local-first invariant #5).
///
/// Where `URLSessionPairingHTTP` carries each `PairingRequest` across the
/// network to the relay's `/pair/*` routes, this adapter hands the request
/// DIRECTLY to a local `PairingRoom` actor — no socket, no JSON, no status
/// codes. It exists so the Mac HOST can drive its own `PairingClient.runHost`
/// against the room it is also serving WITHOUT looping its requests back out
/// over a LAN socket only to re-enter its own process. The iPhone Companion,
/// by contrast, still reaches the Mac-hosted room over the LAN through a real
/// HTTP transport (`URLSessionPairingHTTP` pointed at the Mac's LAN address);
/// only the co-located Host short-circuits through this type.
///
/// All protocol logic lives in `PairingRoom` (the server mirror) and
/// `PairingClient` (the handshake state machine); this is a one-line bridge
/// that forwards a request to `room.handle(_:)` and returns its response. It
/// never fails — `PairingRoom.handle` always yields a `PairingResponse`
/// (including typed `.failure` cases), so `send` cannot throw, but the
/// `PairingHTTP` signature is `throws` for the URLSession adapter's sake and
/// we conform to it unchanged.
///
/// `@unchecked Sendable`: the stored `PairingRoom` is itself an `actor` (so
/// its mutable state is already isolated); this wrapper holds only that
/// immutable reference and adds no mutable state of its own, matching the
/// `@unchecked Sendable` posture of `URLSessionPairingHTTP`.
public final class LocalPairingHTTP: PairingHTTP, @unchecked Sendable {
    private let room: PairingRoom

    public init(room: PairingRoom) {
        self.room = room
    }

    public func send(_ request: PairingRequest) async throws -> PairingResponse {
        await room.handle(request)
    }
}
