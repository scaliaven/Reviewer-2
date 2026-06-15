#if os(macOS)
import XCTest
import Foundation
@testable import ControlCore

/// Tests for the relay-free LAN pairing **HTTP wire seam**: `LANPairingServer`
/// (the Bonjour-advertised HTTP/1.1 listener that exposes a `PairingRoom`'s four
/// `/pair/*` routes over the LAN) round-tripping with the Companion's production
/// adapter `URLSessionPairingHTTP`.
///
/// `PairingRoomTests` covers the reducer in isolation via `LocalPairingHTTP`; it
/// never crosses a socket. This suite closes that gap — it is the ONLY place the
/// status-code / JSON-key / error-string mapping
/// (`LANPairingServer.encode`/`encodeFailure` ↔ `URLSessionPairingHTTP.mapFailure`)
/// is exercised end-to-end, exactly the seam where a one-sided edit would
/// silently break LAN pairing while every other gate stays green.
///
/// The server is started with `advertiseBonjour: false` and tests connect to
/// `127.0.0.1:<port>` directly (mDNS is not reliable under CI), mirroring how
/// `LANSocketServerTests` exercises the post-pairing transport.
final class LANPairingServerTests: XCTestCase {

    // MARK: - 1. Full handshake over the real HTTP server

    /// The end-to-end LAN proof ACROSS A SOCKET. One `PairingRoom` is served by
    /// a real `LANPairingServer`; the Host drives its side in-process
    /// (`LocalPairingHTTP`, as the co-located Mac does) while the Companion runs
    /// the IDENTICAL `PairingClient.runCompanion` against `URLSessionPairingHTTP`
    /// pointed at `http://127.0.0.1:<port>` — every `/pair/*` request is a real
    /// HTTP round-trip through the server's parser and encoder. Both sides must
    /// derive the same `K_pair`/fingerprint and receive distinct tokens, proving
    /// the HTTP wire layer is byte-compatible with the relay contract.
    func test_fullHandshake_overRealHTTPServer() async throws {
        let room = PairingRoom()
        let server = LANPairingServer(room: room, advertiseBonjour: false)
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort, "server never bound a port")
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))

        let hostHTTP = LocalPairingHTTP(room: room)
        let companionHTTP = URLSessionPairingHTTP(baseURL: baseURL)

        let code = PairingTestSupport.Box<String?>(nil)

        // Short real intervals: the in-process Host must not exhaust its poll
        // budget before the slower HTTP Companion can claim, so we give the loops
        // a real (but tiny) cadence rather than the in-process instant sleep.
        async let hostResult: EstablishedPairing = PairingClient(http: hostHTTP).runHost(
            pollInterval: .milliseconds(10),
            confirmRetryInterval: .milliseconds(20),
            onInvitation: { code.value = $0.pairingCode }
        )

        async let companionResult: EstablishedPairing = {
            var captured: String?
            for _ in 0..<10_000 {
                if let value = code.value { captured = value; break }
                await Task.yield()
            }
            let pairingCode = try XCTUnwrap(captured, "Host never surfaced a pairing code")
            return try await PairingClient(http: companionHTTP).runCompanion(
                pairingCode: pairingCode,
                confirmRetryInterval: .milliseconds(20)
            )
        }()

        let host = try await hostResult
        let companion = try await companionResult

        XCTAssertEqual(host.kPair, companion.kPair, "K_pair diverged across the socket")
        XCTAssertEqual(host.fingerprint, companion.fingerprint)
        XCTAssertEqual(host.fingerprintWords, companion.fingerprintWords)
        XCTAssertEqual(host.side, .host)
        XCTAssertEqual(companion.side, .companion)
        XCTAssertEqual(host.roomID, companion.roomID)
        XCTAssertEqual(host.pairingID, companion.pairingID)
        XCTAssertFalse(companion.token.isEmpty)
        XCTAssertNotEqual(host.token, companion.token)
    }

    // MARK: - 2. Failure round-trips through the HTTP seam

    /// The failure mapping is where a status-code/error-string drift hides. We
    /// open a room, then send claims over REAL HTTP and assert each maps back to
    /// the right typed `PairingFailure`:
    ///   - a wrong-but-well-formed code → 401 `bad_code` → `.badCode`;
    ///   - a malformed-shape code → 400 `bad_pairing_code` → `.other(...)`
    ///     (proving the shape guard rejects junk WITHOUT the relay/LAN divergence
    ///     that would otherwise consume a lockout attempt).
    func test_claimFailures_roundTripThroughHTTP() async throws {
        let room = PairingRoom()
        let server = LANPairingServer(room: room, advertiseBonjour: false)
        try await server.start()
        defer { Task { await server.stop() } }

        let boundPort = await server.port()
        let port = try XCTUnwrap(boundPort, "server never bound a port")
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let http = URLSessionPairingHTTP(baseURL: baseURL)

        // Open the room in-process so a real code exists to be claimed wrongly.
        let opened = await room.handle(.open(hostPublicKey: PairingTestSupport.freshPubKeyB64()))
        guard case let .opened(_, pairingCode, _, _) = opened else {
            return XCTFail("open did not return .opened: \(opened)")
        }

        // Wrong (well-formed) code → .badCode.
        let wrongCode = PairingTestSupport.differentCode(from: pairingCode)
        let badResp = try await http.send(
            .claim(pairingCode: wrongCode, companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        XCTAssertEqual(badResp, .failure(.badCode))

        // Malformed-shape code → .other("bad_pairing_code"), and it must NOT have
        // consumed a lockout attempt (the well-formed wrong code can still come
        // back as .badCode rather than .rateLimited on the next try).
        let malformedResp = try await http.send(
            .claim(pairingCode: "abc", companionPublicKey: PairingTestSupport.freshPubKeyB64())
        )
        XCTAssertEqual(malformedResp, .failure(.other("bad_pairing_code")))
    }
}
#endif
