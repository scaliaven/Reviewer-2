#if os(iOS)
import Foundation
import CryptoKit
import ControlCore

/// Persisted snapshot of a completed pairing.
///
/// Captures everything needed to reconstruct a `FrameLink` and a
/// `HubSocketClient` across app launches: `K_pair` (raw bytes),
/// `pairing_id`, `room_id`, the bearer `token`, the device `side`, and
/// the two per-direction sequence counters (`nextOutboundSeq` and
/// `lastInboundSeq`).
struct PersistedPairing: Equatable {
    let pairingID: String
    let roomID: UUID
    let kPair: SymmetricKey
    let token: String
    let side: PairingSide
    let fingerprintWords: [String]
    let nextOutboundSeq: UInt64
    let lastInboundSeq: UInt64?
    let hubURL: String

    // MARK: - Key

    private static let account = "companion_pairing"

    // MARK: - Save / load / delete

    static func load() -> PersistedPairing? {
        guard let data = KeychainStore.get(account: account) else { return nil }
        return decode(data)
    }

    func save() {
        let data = encode()
        _ = KeychainStore.set(data, account: Self.account)
    }

    static func delete() {
        _ = KeychainStore.delete(account: account)
    }

    // MARK: - Bridge to domain types

    /// Builds the `FrameLink` this persisted snapshot represents.
    func makeFrameLink() -> FrameLink {
        FrameLink(
            pairing: makeEstablishedPairing(),
            nextOutboundSeq: nextOutboundSeq,
            lastInboundSeq: lastInboundSeq
        )
    }

    /// Builds the `EstablishedPairing` needed by `FrameLink` and `HubSocketClient`.
    func makeEstablishedPairing() -> EstablishedPairing {
        let fpData = fingerprintData()
        return EstablishedPairing(
            pairingID: pairingID,
            roomID: roomID,
            kPair: kPair,
            fingerprint: fpData,
            fingerprintWords: fingerprintWords,
            token: token,
            side: side
        )
    }

    // MARK: - Encoding

    /// V1 blob layout (all integers big-endian):
    ///   magic(4) version(1) pairingID_len(1) pairingID(var)
    ///   roomID(16) kPair_len(1) kPair(var) token_len(2) token(var)
    ///   side(1) fpWordCount(1) fpWords(var, each len+bytes)
    ///   nextOutboundSeq(8) lastInboundSeqFlag(1) lastInboundSeq(8, conditional)
    private static let magic: UInt32 = 0x43545031  // "CTP1"
    private static let version: UInt8 = 1

    private func encode() -> Data {
        var out = Data()
        out.append(Self.uint32(Self.magic))
        out.append(Self.version)

        let pid = Data(pairingID.utf8)
        out.append(Self.uint8(UInt8(pid.count)))
        out.append(pid)

        out.append(PairingKeyAgreement.roomIDBytes(roomID))

        let keyBytes = kPair.withUnsafeBytes { Data($0) }
        out.append(Self.uint8(UInt8(keyBytes.count)))
        out.append(keyBytes)

        let tok = Data(token.utf8)
        out.append(Self.uint16(UInt16(tok.count)))
        out.append(tok)

        out.append(side == .companion ? UInt8(0x02) : UInt8(0x01))

        out.append(Self.uint8(UInt8(fingerprintWords.count)))
        for word in fingerprintWords {
            let wb = Data(word.utf8)
            out.append(Self.uint8(UInt8(wb.count)))
            out.append(wb)
        }

        out.append(Self.uint64(nextOutboundSeq))
        if let seq = lastInboundSeq {
            out.append(UInt8(1))
            out.append(Self.uint64(seq))
        } else {
            out.append(UInt8(0))
        }

        let hubURLData = Data(hubURL.utf8)
        out.append(Self.uint16(UInt16(hubURLData.count)))
        out.append(hubURLData)

        return out
    }

    private static func decode(_ data: Data) -> PersistedPairing? {
        var offset = 0

        func read(_ count: Int) -> Data? {
            guard offset + count <= data.count else { return nil }
            let slice = data[offset..<offset + count]
            offset += count
            return Data(slice)
        }

        guard read(4) == uint32(Self.magic) else { return nil }
        guard read(1)?.first == Self.version else { return nil }

        let pidLen = Int(read(1)?.first ?? 0)
        guard let pidData = read(pidLen),
              let pairingID = String(data: pidData, encoding: .utf8)
        else { return nil }

        guard let uuidData = read(16) else { return nil }
        let roomID = uuidData.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }

        let keyLen = Int(read(1)?.first ?? 0)
        guard let keyData = read(keyLen) else { return nil }
        let kPair = SymmetricKey(data: keyData)

        guard let tokLenData = read(2) else { return nil }
        let tokLen = Int(uint16(from: tokLenData))
        guard let tokData = read(tokLen),
              let token = String(data: tokData, encoding: .utf8)
        else { return nil }

        let sideByte = read(1)?.first ?? 0x02
        let side: PairingSide = sideByte == 0x01 ? .host : .companion

        let fpCount = Int(read(1)?.first ?? 0)
        var words: [String] = []
        for _ in 0..<fpCount {
            let wLen = Int(read(1)?.first ?? 0)
            guard let wData = read(wLen),
                  let word = String(data: wData, encoding: .utf8)
            else { return nil }
            words.append(word)
        }

        guard let nextSeqData = read(8) else { return nil }
        let nextOutboundSeq = uint64(from: nextSeqData)
        let hasLast = read(1)?.first == 1
        let lastInboundSeq: UInt64?
        if hasLast {
            guard let lastSeqData = read(8) else { return nil }
            lastInboundSeq = uint64(from: lastSeqData)
        } else {
            lastInboundSeq = nil
        }

        // hubURL is at the end; tolerate older persisted pairings that lack it.
        let hubURL: String
        if offset < data.count {
            guard let hubURLLenData = read(2) else { return nil }
            let hubURLLen = Int(uint16(from: hubURLLenData))
            if let hubURLData = read(hubURLLen),
               let decoded = String(data: hubURLData, encoding: .utf8) {
                hubURL = decoded
            } else {
                hubURL = ""
            }
        } else {
            hubURL = ""
        }

        guard offset == data.count else { return nil }

        return PersistedPairing(
            pairingID: pairingID,
            roomID: roomID,
            kPair: kPair,
            token: token,
            side: side,
            fingerprintWords: words,
            nextOutboundSeq: nextOutboundSeq,
            lastInboundSeq: lastInboundSeq,
            hubURL: hubURL
        )
    }

    // MARK: - Fingerprint reconstitution

    /// Re-derives the raw 6-byte fingerprint from K_pair and room_id
    /// (the same computation both sides do during pairing).
    private func fingerprintData() -> Data {
        PairingFingerprint.bytes(kPair: kPair, roomIDBytes: PairingKeyAgreement.roomIDBytes(roomID))
    }

    // MARK: - Byte helpers

    private static func uint8(_ v: UInt8) -> Data { Data([v]) }
    private static func uint16(_ v: UInt16) -> Data {
        var be = v.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }
    private static func uint32(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }
    private static func uint64(_ v: UInt64) -> Data {
        var be = v.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }
    private static func uint16(from data: Data) -> UInt16 {
        var value: UInt16 = 0
        for byte in data { value = (value << 8) | UInt16(byte) }
        return value
    }
    private static func uint64(from data: Data) -> UInt64 {
        var value: UInt64 = 0
        for byte in data { value = (value << 8) | UInt64(byte) }
        return value
    }
}
#endif
