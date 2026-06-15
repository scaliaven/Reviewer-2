import Foundation
import CryptoKit
@testable import ControlCore

/// Shared fixtures for the relay-free LAN pairing tests, so `PairingRoomTests`
/// (reducer) and `LANPairingServerTests` (HTTP wire seam) don't each re-roll the
/// same pubkey/code/box helpers.
enum PairingTestSupport {

    /// Generate a fresh, valid base64 32-byte X25519 public key. The room's
    /// claim/open routes mirror the relay's `isBase64X25519Pubkey` validation,
    /// so test pubkeys must be real Curve25519 keys, not arbitrary base64.
    static func freshPubKeyB64() -> String {
        Curve25519.KeyAgreement.PrivateKey()
            .publicKey.rawRepresentation.base64EncodedString()
    }

    /// A six-digit code guaranteed different from `code` (so a "wrong code" claim
    /// is deterministically wrong regardless of the random mint).
    static func differentCode(from code: String) -> String {
        let digits = Array(code)
        guard let last = digits.last, let value = last.wholeNumberValue else { return "000000" }
        let bumped = (value + 1) % 10
        let candidate = String(digits.dropLast()) + String(bumped)
        let tail = String(candidate.suffix(6))
        return tail.count >= 6 ? tail : String(repeating: "0", count: 6 - tail.count) + tail
    }

    /// A tiny `Sendable` box so a Host's `onInvitation` closure can hand the
    /// six-digit code to a concurrently-running Companion task without a
    /// captured-`var` data race.
    final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ initial: Value) { stored = initial }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }
}
