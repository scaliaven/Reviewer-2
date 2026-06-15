import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Cross-runtime proof that a **remote-SSH approval surfaces on the Mac**.
///
/// The pinned `FRAME_HEX` below was sealed by the Python remote edge
/// (`controlbridge.forward` → `controlbridge.crypto`, the `companion` leg of a
/// Mac↔edge Pairing) for an `approval_requested` `ControlEvent`, using the
/// shared KAT `K_pair` (the same vector pinned in `CryptoInteropKATTests` /
/// `test_kat_interop.py`) and a fixed nonce. Here the **Mac's host-side
/// `FrameLink` opens and applies it** — so a `rm -rf node_modules/` approval
/// raised by a remote agent lands in the Mac ledger exactly as a local one
/// would, ready to re-project to the iPhone. If either runtime drifts a byte
/// (AAD order, direction binding, envelope/event JSON, wire offsets) this goes
/// red.
@Suite("Remote edge → Mac FrameLink (cross-runtime)")
struct RemoteEdgeIngestKATTests {

    // Shared KAT vector (identical bytes to CryptoInteropKATTests).
    static let kPairHex = "29534d7dd61da66dc11e31c7a46e514b1cb06d95d83869346cb6c1917977bdc3"
    static let pairingID = "pair-kat-0001"
    // room_id 000102…0f as a UUID (its raw 16 bytes).
    static let roomID = UUID(uuid: (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15))

    // The Python-edge-sealed approval_requested frame (companion→host, seq 0).
    static let frameHex =
        "130000000000000000000102030405060708090a0b" +
        "2da12e96356a9ef9bb610f8126fae67bb30ba936d68685a3661030b9d26a2a72" +
        "1dbb02629383cdd825a9bfde8b6b12ce8d109d35ea9d831fcbf96afec408c7b0" +
        "2fe1c5f4bf50ce5327d2b481c40252a78b82fe07c75cd4dd511a0662026b38ab" +
        "4513b14f435ec64ddb39b0a8c051fa50a0a9c7a3f2151c56100b6d21a06d5b66" +
        "d3fb2fa804584eb38ea32554b6aae42aa29ed5043485c838476cd5d94ca5db3b" +
        "ce6e2d0abd509179f3d61cdc2928c0c887cac6cd78fdf2028a09e8dbfd8d716f" +
        "fb2990a43982eb4b99feefb32064e16fc4e3523c30073b76007343eac3e4ff60" +
        "e9c9f440c955bc622984e757c19c6a029e28bcd43ab1c4fd22f68223f1507922" +
        "a8256344418f12cae495386ad3570dbfeee4267297fda9ebd1c6502904928519" +
        "e4d3fb72d68948a817d2456ea4eb2172c1c092674697a4a5cbb6a1bd737a3822" +
        "51879fc930b470ef3e46636e1cb354b3ac4c387f8c6613af4d4481f8713a55dc" +
        "c7d869b6726933da1f87ec18a723f4d01119db90cf1cbaec758e2e6b7fe77b29" +
        "bfe87d6ea616e1a2b144e7d421825988cca258700ed36f"

    static func data(fromHex hex: String) -> Data {
        var out = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            out.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        return out
    }

    static func macHostPairing() -> EstablishedPairing {
        EstablishedPairing(
            pairingID: pairingID,
            roomID: roomID,
            kPair: SymmetricKey(data: data(fromHex: kPairHex)),
            fingerprint: data(fromHex: "095b90eb6b86"),
            fingerprintWords: ["a", "b", "c", "d", "e", "f"],
            token: "mac-host",
            side: .host)
    }

    static let remoteSession = SessionIdentity(
        host: "remote-host", agent: .claudeCode, agentLocalID: "r1")

    @Test
    func macIngestsRemoteEdgeApprovalRequest() throws {
        // The Mac already knows the remote session exists (the edge announced
        // it just before). Pre-seed it through the reducer.
        var ledger = SessionLedger()
        ledger.apply(
            .sessionStarted(SessionStartedPayload(
                sessionID: Self.remoteSession, agent: .claudeCode,
                title: "remote-build", summary: "", initialStage: .running)),
            at: Date(timeIntervalSince1970: 1_700_000_000))

        var mac = FrameLink(pairing: Self.macHostPairing(), ledger: ledger)
        let frame = Self.data(fromHex: Self.frameHex)

        let outcome = try mac.ingest(frame)
        guard case let .applied(event) = outcome else {
            Issue.record("expected the frame to apply, got \(outcome)")
            return
        }
        #expect(event.kindString == "approval_requested")

        // The remote approval is now live in the Mac's ledger.
        let record = mac.ledger.records[Self.remoteSession]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingApprovalID == "ap-remote-1")
        #expect(record?.pendingApproval?.affectedPath == "node_modules/")
        #expect(record?.pendingApproval?.summary == "wants to run `rm -rf node_modules/`")
    }

    @Test
    func wrongDirectionRejectsTheRemoteFrame() throws {
        // A Companion-side FrameLink expects Host→Companion; the edge sealed
        // Companion→Host, so the tag must fail (no plaintext leaks).
        let companion = EstablishedPairing(
            pairingID: Self.pairingID, roomID: Self.roomID,
            kPair: SymmetricKey(data: Self.data(fromHex: Self.kPairHex)),
            fingerprint: Self.data(fromHex: "095b90eb6b86"),
            fingerprintWords: ["a", "b", "c", "d", "e", "f"],
            token: "companion", side: .companion)
        var link = FrameLink(pairing: companion)
        #expect(throws: FrameLink.LinkError.authenticationFailed) {
            try link.ingest(Self.data(fromHex: Self.frameHex))
        }
    }
}
