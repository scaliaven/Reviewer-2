#if os(macOS)
import Foundation
import CryptoKit

/// Persisted snapshot of a completed Host-side pairing stored in the macOS
/// Keychain. Shares the iOS `PersistedPairing` V1 framing (magic "CTP1",
/// version 1) but uses a DELIBERATELY DIFFERENT field layout: the Host has no
/// per-direction seq counters to restore, so this blob omits the
/// `nextOutboundSeq`/`lastInboundSeq` fields the iOS layout carries before
/// `hubURL`. The two are intentionally NOT cross-decodable — each side decodes
/// only blobs it wrote.
public struct MacPersistedPairing: Equatable {
    public let pairingID: String
    public let roomID: UUID
    public let kPair: SymmetricKey
    public let token: String
    public let side: PairingSide
    public let fingerprintWords: [String]
    public let hubURL: String

    public init(
        pairingID: String,
        roomID: UUID,
        kPair: SymmetricKey,
        token: String,
        side: PairingSide,
        fingerprintWords: [String],
        hubURL: String
    ) {
        self.pairingID = pairingID
        self.roomID = roomID
        self.kPair = kPair
        self.token = token
        self.side = side
        self.fingerprintWords = fingerprintWords
        self.hubURL = hubURL
    }

    private static let account = "host_pairing"

    public static func load() -> MacPersistedPairing? {
        guard let data = MacKeychainStore.get(account: account) else { return nil }
        return decode(data)
    }

    public func save() {
        let data = encode()
        _ = MacKeychainStore.set(data, account: Self.account)
    }

    public static func delete() {
        _ = MacKeychainStore.delete(account: account)
    }

    public func makeEstablishedPairing() -> EstablishedPairing {
        let fpData = PairingFingerprint.bytes(
            kPair: kPair, roomIDBytes: PairingKeyAgreement.roomIDBytes(roomID)
        )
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

    // MARK: - Encoding (V1)

    private static let magic: UInt32 = 0x43545031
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

        let hubData = Data(hubURL.utf8)
        out.append(Self.uint16(UInt16(hubData.count)))
        out.append(hubData)

        return out
    }

    private static func decode(_ data: Data) -> MacPersistedPairing? {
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

        return MacPersistedPairing(
            pairingID: pairingID,
            roomID: roomID,
            kPair: kPair,
            token: token,
            side: side,
            fingerprintWords: words,
            hubURL: hubURL
        )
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
    private static func uint16(from data: Data) -> UInt16 {
        var value: UInt16 = 0
        for byte in data { value = (value << 8) | UInt16(byte) }
        return value
    }
}
#endif
