#if os(iOS)
import Foundation
import SwiftUI
import ControlCore

/// The iPhone companion's app-level controller: the `@Observable` shell the
/// SwiftUI views bind to. It owns the Companion end of a Pairing
/// (`FrameLink`) and drives the approve/deny round-trip.
///
/// On launch it restores a persisted pairing from the Keychain (if present)
/// and reconnects to the Hub. Pairing changes (Hub or demo) are persisted
/// immediately so app kills / relaunches do not lose the session.
@MainActor
@Observable
public final class CompanionAppModel {

    public enum Phase: Equatable {
        /// No Pairing yet — show the pairing screen.
        case unpaired
        /// Paired (demo): show the session list.
        case paired
        /// Restored from Keychain, Hub reconnect in flight.
        case reconnecting
    }

    public private(set) var phase: Phase = .unpaired

    /// The 6-word verification fingerprint to compare out-of-band (rendered
    /// on the pairing-success screen).
    public private(set) var fingerprintWords: [String] = []

    /// The session list, in attention-first display order (a pure projection
    /// of the mirror, recomputed after every change so SwiftUI re-renders).
    public private(set) var sessions: [SessionRecord] = []

    /// Count of sessions currently blocking on the user.
    public private(set) var attentionCount: Int = 0

    /// A short, human status line for the most recent decision (demo HUD).
    public private(set) var lastActionNote: String?
    public private(set) var pairingError: String?
    public private(set) var isPairingInFlight: Bool = false

    /// The currently-active transport (for UI display).
    public private(set) var activeTransport: String = ""

    private var companion: FrameLink?
    private var host: LoopbackHost?
    private var transportManager: TransportManager?
    private let liveActivity = LiveActivityController()

    /// Which edition this build is (free LAN-only vs paid off-LAN). Drives every
    /// relay/Hub gate below. There is deliberately **no default**: every caller
    /// must choose an edition explicitly, so a future call site can never silently
    /// fall back to the paid edition. The free app shell passes `.lanOnly`.
    private let edition: CompanionEdition

    public init(edition: CompanionEdition) {
        self.edition = edition
        restorePersistedPairing()
    }

    // MARK: - Persistence / reconnect

    private func onTransportChange(_ transport: TransportSelector.Transport?) {
        switch transport {
        case .lan, .hub:
            activeTransport = (transport == .lan) ? "LAN" : "Hub"
            lastActionNote = "\(activeTransport) connected"
            phase = .paired
        case .apns:
            activeTransport = "APNs"
            lastActionNote = "Waiting for peer (APNs wake queued)"
        case nil:
            activeTransport = ""
            // A transient drop (both legs momentarily down) must NOT tear down
            // the paired session list or prompt a destructive re-pair — the
            // credentials are still valid and TransportManager is already
            // reconnecting in the background. Hold a non-destructive
            // reconnecting state and let a successful reconnect flip us back to
            // .paired. (An authoritative failure — revoked token — is a
            // separate future signal, not "no transport right now".)
            if companion != nil {
                phase = .reconnecting
                lastActionNote = "Reconnecting…"
            }
        }
    }

    private func restorePersistedPairing() {
        guard let persisted = PersistedPairing.load() else { return }
        companion = persisted.makeFrameLink()
        host = nil
        fingerprintWords = persisted.fingerprintWords
        phase = .reconnecting
        lastActionNote = nil
        pairingError = nil
        refresh()

        // The edition decides whether we may dial the relay on restore. A free
        // (lanOnly) build returns nil unconditionally — so a persisted Hub URL
        // (even one migrated from the paid app) can NEVER light the relay leg
        // (invariant #5; `CompanionEdition.effectiveHubURL` is the proven guard).
        // The paid build parses the persisted URL and dials it; an empty or
        // unparseable value stays dark (no hardcoded relay fallback).
        let hubURL = edition.effectiveHubURL(persistedHubURL: persisted.hubURL)
        startTransport(TransportManager(hubURL: hubURL, pairing: persisted))
    }

    /// Wires a transport manager to this model and starts it: inbound frames
    /// ingest into the mirror, transport changes drive `phase`/`activeTransport`.
    private func startTransport(_ manager: TransportManager) {
        transportManager = manager
        let lastInboundSeq = companion?.lastInboundSeq
        Task {
            await manager.start(
                lastInboundSeq: lastInboundSeq,
                onFrame: { [weak self] frame in
                    await self?.ingestFrame(frame)
                },
                onReset: { [weak self] in
                    await self?.handleReset()
                },
                onTransportChange: { [weak self] transport in
                    await self?.onTransportChange(transport)
                }
            )
        }
    }

    private func persistCompanion(hubURL: String = "") {
        guard let companion else { return }
        // A free (lanOnly) build never persists a Hub URL, so a relay address can
        // never linger in the Keychain to be dialed on a later launch.
        let urlToPersist = edition.offLANEnabled
            ? (hubURL.isEmpty ? (transportManager?.hubURL?.absoluteString ?? "") : hubURL)
            : ""
        PersistedPairing(
            pairingID: companion.pairing.pairingID,
            roomID: companion.pairing.roomID,
            kPair: companion.pairing.kPair,
            token: companion.pairing.token,
            side: companion.pairing.side,
            fingerprintWords: fingerprintWords,
            nextOutboundSeq: companion.nextOutboundSeq,
            lastInboundSeq: companion.lastInboundSeq,
            hubURL: urlToPersist
        ).save()
    }

    // MARK: - Pairing (demo)

    /// Derives a fresh local pairing and seeds the scripted demo scenario into
    /// the mirror. Real crypto, no relay (see `DemoPairing`).
    public func startDemoPairing() {
        if let transportManager {
            Task { await transportManager.stop() }
        }
        transportManager = nil
        let pair = DemoPairing.make()
        var companion = FrameLink(pairing: pair.companion)
        var host = LoopbackHost(pairing: pair.host)
        let now = Date()
        for (event, at) in DemoScenario.script(now: now) {
            if let frame = try? host.emit(event, at: at) {
                _ = try? companion.ingest(frame)
            }
        }
        self.companion = companion
        self.host = host
        self.fingerprintWords = pair.companion.fingerprintWords
        self.phase = .paired
        self.lastActionNote = nil
        self.pairingError = nil
        refresh()
    }

    /// Performs relay-free LAN pairing with a six-digit code: discovers the Mac
    /// advertising the pairing service over Bonjour and runs the *identical*
    /// six-digit handshake against it over the LAN — no relay, internet optional
    /// (local-first invariant #5; docs/design/pairing.md §5.5 path 1).
    public func startLANPairing(pairingCode: String) async {
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 6, code.allSatisfy(\.isNumber) else {
            pairingError = "Enter a valid 6-digit pairing code."
            return
        }

        isPairingInFlight = true
        pairingError = nil
        defer { isPairingInFlight = false }

        guard let macURL = await LANPairingDiscovery().discover() else {
            pairingError = "No Mac found on this Wi-Fi. Make sure Reviewer 2 on your Mac is showing a pairing code and both devices are on the same network."
            return
        }

        // Relay-free: the LAN leg (Bonjour, by room id) carries everything and
        // the Hub leg stays dark (nil hubURL). Persist an empty Hub URL too, so a
        // later restore stays LAN-only.
        await completeCompanionPairing(
            http: URLSessionPairingHTTP(baseURL: macURL),
            pairingCode: code,
            hubURL: nil,
            persistedHubURL: "",
            successNote: "Paired over Wi-Fi",
            failureNote: "Pairing failed. Check that both devices are on the same Wi-Fi."
        )
    }

    /// Performs real Hub-mediated pairing with a six-digit code (off-LAN path).
    public func startHubPairing(pairingCode: String, hubURL: String) async {
        // Hard gate: a free (lanOnly) build refuses off-LAN pairing before any
        // network call. The relay-pairing UI is also absent from that build, so
        // this is defense-in-depth — it cannot be reached through the UI, and if
        // it somehow is (a future caller, a deep link, a test) it fails closed.
        guard edition.allowsHubPairing else {
            pairingError = "Off-LAN pairing isn’t available in Reviewer 2 Free. Pair over Wi-Fi instead."
            return
        }
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 6, code.allSatisfy(\.isNumber) else {
            pairingError = "Enter a valid 6-digit pairing code."
            return
        }
        let trimmedHubURL = hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHubURL.isEmpty else {
            pairingError = "Enter your relay's URL (e.g. https://your-relay.workers.dev)."
            return
        }
        guard let url = URL(string: trimmedHubURL), url.scheme != nil, url.host != nil else {
            pairingError = "Enter a valid Hub URL."
            return
        }

        isPairingInFlight = true
        pairingError = nil
        defer { isPairingInFlight = false }

        await completeCompanionPairing(
            http: URLSessionPairingHTTP(baseURL: url),
            pairingCode: code,
            hubURL: url,
            persistedHubURL: trimmedHubURL,
            successNote: "Paired to Hub",
            failureNote: "Pairing failed. Check network and Hub URL."
        )
    }

    /// Shared tail for both pairing paths. Runs the Companion handshake over
    /// `http`, wires the transport manager, flips to the paired session list,
    /// and persists. The callers differ only in how they obtain `http` (relay
    /// URL vs Bonjour-discovered Mac) and which Hub URL the post-pairing
    /// transport uses. Must be called with `isPairingInFlight` already set.
    private func completeCompanionPairing(
        http: PairingHTTP,
        pairingCode code: String,
        hubURL: URL?,
        persistedHubURL: String,
        successNote: String,
        failureNote: String
    ) async {
        do {
            if let transportManager {
                await transportManager.stop()
            }
            transportManager = nil
            let client = PairingClient(http: http)
            let established = try await client.runCompanion(pairingCode: code)
            companion = FrameLink(pairing: established)
            host = nil

            let manager = TransportManager(
                hubURL: hubURL,
                pairing: PersistedPairing(
                    pairingID: established.pairingID,
                    roomID: established.roomID,
                    kPair: established.kPair,
                    token: established.token,
                    side: established.side,
                    fingerprintWords: established.fingerprintWords,
                    nextOutboundSeq: 0,
                    lastInboundSeq: nil,
                    hubURL: persistedHubURL
                )
            )
            startTransport(manager)

            fingerprintWords = established.fingerprintWords
            phase = .paired
            lastActionNote = successNote
            persistCompanion(hubURL: persistedHubURL)
            refresh()
        } catch let error as PairingError {
            pairingError = pairingErrorMessage(error)
        } catch {
            pairingError = failureNote
        }
    }

    /// Tears down the demo pairing and returns to the pairing screen.
    public func unpair() {
        if let transportManager {
            Task { await transportManager.stop() }
        }
        transportManager = nil
        liveActivity.end()
        companion = nil
        host = nil
        PersistedPairing.delete()
        sessions = []
        attentionCount = 0
        fingerprintWords = []
        lastActionNote = nil
        pairingError = nil
        isPairingInFlight = false
        phase = .unpaired
    }

    // MARK: - Projections the views read

    /// The approval card for a session, or `nil` if it has no pending
    /// approval (the prompt already cleared).
    public func approvalCard(for id: SessionIdentity) -> ApprovalCardModel? {
        guard let companion else { return nil }
        return CompanionSessionViewModel(ledger: companion.ledger).approvalCard(for: id)
    }

    /// The pending choice (id + prompt) for a session, or `nil`.
    public func pendingChoice(for id: SessionIdentity) -> (choiceID: String, prompt: ChoicePrompt)? {
        guard let record = companion?.ledger.records[id],
              let choiceID = record.pendingChoiceID,
              let prompt = record.pendingChoice
        else { return nil }
        return (choiceID, prompt)
    }

    public func record(for id: SessionIdentity) -> SessionRecord? {
        companion?.ledger.records[id]
    }

    // MARK: - User decisions → sealed frames

    /// Resolves an approval: mints the decision from the *current* mirror,
    /// seals it Companion→Host, hands it to the loopback Host, and ingests the
    /// Host's echo so the card clears.
    public func resolveApproval(_ id: SessionIdentity, _ outcome: ApprovalOutcome) {
        let label = outcome.rawValue.replacingOccurrences(of: "_", with: " ")
        send(note: "Sent “\(label)” for \(id.agentLocalID)") { viewModel in
            viewModel.approvalDecision(for: id, outcome: outcome)
        }
    }

    /// Resolves a choice by option index.
    public func resolveChoice(_ id: SessionIdentity, optionIndex: Int, optionLabel: String) {
        send(note: "Chose “\(optionLabel)” for \(id.agentLocalID)") { viewModel in
            viewModel.choiceDecision(for: id, optionIndex: optionIndex)
        }
    }

    private func send(note: String, _ mint: (CompanionSessionViewModel) -> ControlEvent?) {
        guard var companion else { return }
        guard let event = mint(CompanionSessionViewModel(ledger: companion.ledger)) else { return }
        let now = Date()
        guard let frame = try? companion.seal(event, at: now, envelopeID: UUID().uuidString) else { return }

        // Branch only on delivery; the seal above is shared.
        if var host {
            // Demo loopback: the in-process host echoes the resolved state back.
            let replies = (try? host.receive(frame, at: now)) ?? []
            for reply in replies { _ = try? companion.ingest(reply) }
            self.companion = companion
            self.host = host
            lastActionNote = note
        } else if let transportManager {
            self.companion = companion
            persistCompanion()
            Task { await transportManager.send(frame: frame) }
            lastActionNote = note
        } else {
            self.companion = companion
            lastActionNote = "No active transport"
        }
        refresh()
    }

    private func ingestFrame(_ frame: Data) {
        guard var companion else { return }
        _ = try? companion.ingest(frame)
        self.companion = companion
        let lastInboundSeq = companion.lastInboundSeq
        if let transportManager {
            Task { await transportManager.updateLastInboundSeq(lastInboundSeq) }
        }
        persistCompanion()
        refresh()
    }

    /// Handles a Host RESET (§5.7): the Host re-based its outbound seq space (a
    /// restart, or a wrap), so our FrameLink's inbound high-water mark is stale
    /// and would drop the Host's fresh-seq snapshot as replays. Clear the
    /// counters; the snapshot that follows re-applies state idempotently. The
    /// ledger is left intact so the UI doesn't flash empty mid-resync.
    private func handleReset() {
        guard var companion else { return }
        companion.reset()
        self.companion = companion
        if let transportManager {
            Task { await transportManager.updateLastInboundSeq(nil) }
        }
        persistCompanion()
        refresh()
    }

    // MARK: - Recompute observed projections

    private func refresh() {
        guard let companion else {
            sessions = []
            attentionCount = 0
            return
        }
        // Sort once: `attentionSessions` is `orderedRecords.filter(...)`, so
        // reading the view model's projections separately would re-sort the
        // ledger 2–3× per refresh — and refresh runs on every inbound frame.
        let ordered = CompanionSessionViewModel(ledger: companion.ledger).orderedSessions
        let attention = ordered.filter(\.requiresAttention)
        sessions = ordered
        attentionCount = attention.count
        liveActivity.sync(attention: attention, total: ordered.count)
    }

    private func pairingErrorMessage(_ error: PairingError) -> String {
        switch error {
        case .relay(.badCode):
            return "Pairing code is incorrect."
        case .relay(.codeUsedOrExpired):
            return "Pairing code expired or already used."
        case .relay(.rateLimited):
            return "Too many attempts. Ask Mac to re-mint code."
        case .relay(.forbidden):
            return "Pairing request was rejected by Hub."
        case .relay(.fingerprintMismatch):
            return "Fingerprint mismatch. Retry pairing."
        case .pollTimedOut:
            return "Pairing timed out. Try a fresh code."
        default:
            return "Pairing failed. Please retry."
        }
    }
}
#endif
