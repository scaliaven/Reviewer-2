import Foundation
import ControlCore

/// The Mac Host process: binds the local hook socket, maintains the live
/// `SessionLedger` (the source of truth), and renders a terminal view of the
/// sessions Claude Code hooks report. This is the phase-2 Mac core — a real,
/// runnable monitor you point Claude's hooks at via `ControlHookMac`.
///
/// Subcommands:
///   (no args) — normal monitor mode: listen on the hook socket, render sessions.
///   --pair [--hub-url <url>] — run the Hub-mediated pairing handshake.
///
/// Decision policy for round-trip `PermissionRequest` hooks is set by
/// `CONTROL_TOWER_MAC_DECISION` (`allow` | `deny` | `defer`, default `defer`).
/// `defer` is fail-open: the Mac records the request but lets Claude show its
/// own permission dialog. The iPhone companion plugs in here as the real
/// decider (a future wiring); for now the policy is a static choice.
@main
struct ControlMacApp {

    static func main() {
        if CommandLine.arguments.contains("--pair") {
            runPair()
        } else {
            runMonitor()
        }
    }

    // MARK: - Pairing

    static func runPair() {
        let hubURL = parseHubURL()
        print("control-tower mac: pairing with Hub at \(hubURL.absoluteString)")
        print()

        let http = URLSessionPairingHTTP(baseURL: hubURL)
        let client = PairingClient(http: http)

        Task {
            do {
                let pairing = try await client.runHost(
                    onInvitation: { invitation in
                        print("┌─────────────────────────────────────┐")
                        print("│                                     │")
                        print("│   Pairing code: \(invitation.pairingCode.padding(toLength: 6, withPad: " ", startingAt: 0))      │")
                        print("│                                     │")
                        print("│   Enter this code on your iPhone    │")
                        print("│                                     │")
                        print("└─────────────────────────────────────┘")
                        print()
                        print("Room: \(invitation.roomID.uuidString)")
                        print("Expires: \(invitation.expiresAt)")
                        print()
                        print("Waiting for iPhone to enter the code...")
                        fflush(stdout)
                    },
                    onFingerprintReady: { words in
                        print()
                        print("iPhone connected! Verify the fingerprint:")
                        print()
                        print("  \(words.joined(separator: "  "))")
                        print()
                        print("Does your iPhone show the same words? (yes/no): ", terminator: "")
                        fflush(stdout)

                        guard let line = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() else {
                            return false
                        }
                        return line == "yes" || line == "y"
                    }
                )

                let persisted = MacPersistedPairing(
                    pairingID: pairing.pairingID,
                    roomID: pairing.roomID,
                    kPair: pairing.kPair,
                    token: pairing.token,
                    side: pairing.side,
                    fingerprintWords: pairing.fingerprintWords,
                    hubURL: hubURL.absoluteString
                )
                persisted.save()

                print()
                print("✓ Paired successfully!")
                print("  Pairing ID: \(pairing.pairingID)")
                print("  Fingerprint: \(pairing.fingerprintWords.joined(separator: " "))")
                print()
                print("Run `swift run ControlMac` to start monitoring sessions.")
            } catch PairingError.userCancelled {
                print()
                print("✗ Pairing cancelled — fingerprint did not match.")
                exit(1)
            } catch let PairingError.relay(failure) {
                print()
                print("✗ Hub error: \(describe(failure))")
                exit(1)
            } catch {
                print()
                print("✗ Pairing failed: \(error)")
                exit(1)
            }
        }

        // Keep the main thread alive while the async task runs.
        dispatchMain()
    }

    static func parseHubURL() -> URL {
        if let idx = CommandLine.arguments.firstIndex(of: "--hub-url"),
           idx + 1 < CommandLine.arguments.count {
            let raw = CommandLine.arguments[idx + 1]
            if let url = URL(string: raw), url.scheme != nil { return url }
            print("warning: invalid --hub-url '\(raw)', using default")
        }
        return URL(string: "http://127.0.0.1:8787")!
    }

    // MARK: - Monitor state

    /// Lock-guarded monitor so connection threads and rendering don't race.
    final class State: @unchecked Sendable {
        private var monitor = MacSessionMonitor()
        private let lock = NSLock()
        func ingest(_ request: HookRequest, requestID: String, at ts: Date) -> SessionLedger {
            lock.lock(); defer { lock.unlock() }
            monitor.ingest(request, requestID: requestID, at: ts)
            return monitor.ledger
        }
    }

    static func describe(_ failure: PairingFailure) -> String {
        switch failure {
        case .badCode: return "bad pairing code"
        case .codeUsedOrExpired: return "code already used or expired"
        case .rateLimited: return "too many attempts, rate limited"
        case .forbidden: return "forbidden"
        case .fingerprintMismatch: return "fingerprint mismatch"
        case let .other(msg): return msg
        }
    }

    // MARK: - Monitor mode

    static func runMonitor() {
        let path = MacSocketPath.resolve()
        let decision = resolveDecision()
        let state = State()
        let listener = HookSocketListener(socketPath: path)

        if let persisted = MacPersistedPairing.load() {
            let ep = persisted.makeEstablishedPairing()
            FileHandle.standardError.write(Data(
                "control-tower mac: paired with \(ep.pairingID) (\(ep.fingerprintWords.joined(separator: " ")))\n".utf8
            ))
        }

        let banner = """
        control-tower mac: monitoring on \(path)
          decision policy: \(name(decision)) (set CONTROL_TOWER_MAC_DECISION=allow|deny|defer)
          point Claude's hooks at `control-tower-hook`. Ctrl-C to stop.

        """
        FileHandle.standardError.write(Data(banner.utf8))

        do {
            try listener.serve { envelope in
                guard case let .request(request) = envelope.payload else { return nil }
                let ledger = state.ingest(request, requestID: envelope.id, at: envelope.ts)
                render(ledger, lastEvent: request.agentEvent)
                guard request.expectsReply else { return nil }
                let reply = MacSessionMonitor.reply(for: request, directive: decision)
                return HookEnvelope(
                    kind: .reply, id: ULID.generate(), ts: Date(),
                    replyTo: envelope.id, payload: .reply(reply))
            }
        } catch {
            FileHandle.standardError.write(Data("control-tower mac: listener failed: \(error)\n".utf8))
            exit(1)
        }
    }

    // MARK: - Decision policy

    static func resolveDecision() -> MacSessionMonitor.Directive {
        switch ProcessInfo.processInfo.environment["CONTROL_TOWER_MAC_DECISION"]?.lowercased() {
        case "allow": return .allow
        case "deny": return .deny(reason: "denied on the Mac")
        default: return .deferToAgent
        }
    }

    static func name(_ directive: MacSessionMonitor.Directive) -> String {
        switch directive {
        case .allow: return "allow"
        case .allowAlways: return "allow-always"
        case .deny: return "deny"
        case .deferToAgent: return "defer"
        }
    }

    // MARK: - Terminal render

    static func render(_ ledger: SessionLedger, lastEvent: String) {
        let rule = String(repeating: "─", count: 52)
        var out = "\u{001B}[2J\u{001B}[H"
        out += "control-tower · \(ledger.records.count) session(s) · last hook: \(lastEvent)\n"
        out += rule + "\n"
        if ledger.records.isEmpty {
            out += "(no sessions yet — waiting for a hook)\n"
        }
        for record in ledger.orderedRecords {
            let marker = record.requiresAttention ? "●" : "○"
            out += "\(marker) \(record.title)  [\(record.stage.rawValue)]\n"
            if let approval = record.pendingApproval {
                out += "    ⚠︎ \(approval.title): \(approval.summary)\n"
            } else if !record.summary.isEmpty {
                out += "    \(record.summary)\n"
            }
        }
        out += rule + "\n"
        FileHandle.standardOutput.write(Data(out.utf8))
    }
}
