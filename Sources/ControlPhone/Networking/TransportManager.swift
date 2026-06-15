#if os(iOS)
import Foundation
import ControlCore

/// Bridges the pure `TransportSelector` state machine with real network
/// adapters (LAN socket, Hub websocket) and drives the priority logic:
///
///   1. LAN (Bonjour) — used when available; fastest, relay bypassed.
///   2. Hub websocket — always-on standby; works regardless of topology.
///
/// The caller feeds this manager via `start()` and receives frames through
/// a single callback regardless of which transport carried them. Outbound
/// frames are sent over the best available leg automatically.
///
/// This actor owns the lifecycle of its child transports: it creates,
/// connects, disconnects, and tears them down in response to events.
public actor TransportManager {

    // MARK: - Config

    /// The Hub URL to connect to when LAN is not available, or `nil` for a
    /// relay-free LAN pairing. When `nil` the Hub leg is never started: the LAN
    /// leg carries everything and we must NOT dial the relay — it never minted
    /// this token, and contacting it would leak the room id/token and burn
    /// battery on doomed retries (invariants #4 E2E-only and #5 local-first).
    public let hubURL: URL?

    // MARK: - State

    /// The selector drives which leg carries frames.
    private var selector = TransportSelector()

    /// The active LAN adapter (nil when not browsing / not connected).
    private var lan: LANSocketClient?

    /// The active Hub websocket adapter (nil when disconnected).
    private var hub: HubSocketClient?

    /// The pairing credentials needed to build both transports.
    private let pairing: PersistedPairing

    /// The established pairing derived once from `pairing` — used to seal
    /// control frames and to decide inbound frame direction without
    /// re-running the fingerprint derivation on every frame.
    private let established: EstablishedPairing

    /// The last inbound sequence number from the companion's FrameLink,
    /// used to build RESUME (since=N) requests on reconnect.
    private var lastInboundSeq: UInt64?

    /// True while start() has been called and stop() has not.
    private var isRunning = false

    /// Inbound frame filter: control frames are handled here, application
    /// frames are forwarded to the caller.
    private var onFrame: ((Data) async -> Void)?
    private var onTransportChange: ((TransportSelector.Transport?) async -> Void)?
    /// Fired when the Host signals RESET (§5.7) — the model must re-base its
    /// FrameLink so the Host's fresh-seq frames are accepted, not dropped.
    private var onReset: (() async -> Void)?

    // MARK: - Heartbeat timer

    /// A periodic task that fires heartbeat events to the selector so it
    /// can accrue `hubDownFor` and eventually qualify for APNs (§5.5).
    ///
    /// This is a `Task` loop, not a `Timer`: `Timer.scheduledTimer` installs
    /// onto the *current* thread's RunLoop, but this actor's methods run on a
    /// cooperative-pool thread with no running RunLoop, so a Timer here would
    /// never fire. A `Task.sleep` loop ticks regardless of RunLoop.
    private var heartbeatTask: Task<Void, Never>?
    private static let heartbeatInterval: TimeInterval = 3.0

    // MARK: - Init

    init(hubURL: URL?, pairing: PersistedPairing) {
        self.hubURL = hubURL
        self.pairing = pairing
        self.established = pairing.makeEstablishedPairing()
    }

    // MARK: - Start / stop

    /// Starts browsing for LAN and connects to the Hub websocket in parallel.
    ///
    /// Frames from whichever transport wins arrive via `onFrame`. The
    /// `onTransportChange` callback fires whenever the chosen transport
    /// switches (e.g. LAN drops, Hub takes over).
    ///
    /// - Parameter lastInboundSeq: the companion's current high-water mark
    ///   for inbound sequence numbers. Used to build RESUME (since=N)
    ///   requests when a transport connects or reconnects.
    public func start(
        lastInboundSeq: UInt64? = nil,
        onFrame: @escaping @Sendable (Data) async -> Void,
        onReset: @escaping @Sendable () async -> Void = {},
        onTransportChange: @escaping @Sendable (TransportSelector.Transport?) async -> Void
    ) {
        self.lastInboundSeq = lastInboundSeq
        self.onFrame = onFrame
        self.onReset = onReset
        self.onTransportChange = onTransportChange
        isRunning = true

        startLAN()
        if hubURL != nil { startHub() }
        startHeartbeat()
    }

    /// Updates the last inbound seq so RESUME requests are accurate.
    public func updateLastInboundSeq(_ seq: UInt64?) {
        lastInboundSeq = seq
    }

    /// Tears down both transports and stops the heartbeat timer.
    public func stop() {
        isRunning = false
        heartbeatTask?.cancel()
        heartbeatTask = nil

        if let lan {
            Task { await lan.stop() }
            self.lan = nil
        }
        if let hub {
            Task { await hub.disconnect() }
            self.hub = nil
        }
        onFrame = nil
        onReset = nil
        onTransportChange = nil
    }

    /// Sends one outbound frame over the best available transport.
    ///
    /// Preference order: LAN > Hub. If neither is available the frame is
    /// silently dropped (the caller will see no ack).
    public func send(frame: Data) async {
        await sendOverBestTransport(frame)
    }

    private func sendOverBestTransport(_ frame: Data) async {
        switch selector.chosenTransport {
        case .lan:
            await lan?.send(frame: frame)
        case .hub:
            try? await hub?.send(frame: frame)
        case .apns, nil:
            break
        }
    }

    // MARK: - LAN

    private func startLAN() {
        let client = LANSocketClient(roomID: pairing.roomID)
        lan = client
        Task {
            await client.start(
                onConnect: { [weak self] in
                    await self?.handleLANConnected()
                },
                onFrame: { [weak self] frame in
                    await self?.handleInboundFrame(frame, via: .lan)
                },
                onClose: { [weak self] reason in
                    await self?.handleLANLost(reason: reason)
                }
            )
        }
    }

    private func handleLANConnected() async {
        selector = selector.applying(.lanEstablished)
        notifyTransportChange()
        await sendResume()
    }

    private func handleLANLost(reason: String) async {
        lan = nil
        selector = selector.applying(.lanLost)
        notifyTransportChange()
    }

    // MARK: - Hub

    /// Builds a fresh Hub client, wires its callbacks, connects, and marks the
    /// leg up on success. Shared by the initial connect and the reconnect loop.
    private func connectHub() async throws {
        guard let hubURL else { return }
        let client = HubSocketClient(baseURL: hubURL, roomID: pairing.roomID, token: pairing.token)
        hub = client
        try await client.connect(
            onFrame: { [weak self] frame in
                await self?.handleInboundFrame(frame, via: .hub)
            },
            onClose: { [weak self] reason in
                await self?.handleHubDisconnect(reason: reason)
            }
        )
        await handleHubConnected()
    }

    private func startHub() {
        Task {
            do {
                try await connectHub()
            } catch {
                await handleHubDisconnect(reason: "Hub connect failed: \(error.localizedDescription)")
            }
        }
    }

    private func handleHubConnected() async {
        selector = selector.applying(.hubConnected)
        notifyTransportChange()
        await sendResume()
    }

    private func handleHubDisconnect(reason: String) async {
        hub = nil
        selector = selector.applying(.hubDisconnected)
        notifyTransportChange()

        // Hub is standby when LAN is up. Only reconnect when LAN is down.
        if selector.lan == .down {
            reconnectHub()
        }
    }

    /// Reconnects the Hub websocket with exponential backoff.
    /// Sends RESUME (since=N) on successful reconnect.
    /// Bail if LAN comes up or stop() is called.
    private func reconnectHub() {
        Task {
            var delay: Duration = .seconds(1)
            let maxBackoff: Duration = .seconds(30)
            while selector.lan == .down && isRunning {
                try? await Task.sleep(for: delay)
                guard selector.lan == .down, isRunning else { return }
                do {
                    try await connectHub()
                    return
                } catch {
                    delay = min(delay * 2, maxBackoff)
                }
            }
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeatInterval))
                if Task.isCancelled { return }
                await self?.tickHeartbeat()
            }
        }
    }

    private func tickHeartbeat() async {
        selector = selector.applying(.heartbeat(elapsed: .seconds(Self.heartbeatInterval)))
        let heartbeatFrame = ControlFrame.heartbeat
        do {
            var link = FrameLink(pairing: established)
            let wireFrame = try link.sealControl(heartbeatFrame)
            await sendOverBestTransport(wireFrame)
        } catch {
            // Failed to seal heartbeat — skip silently.
        }
    }

    // MARK: - Frame dispatch

    /// Processes an inbound wire frame. Control frames (event_class 0x01)
    /// are handled here; all other frames are forwarded to the caller.
    private func handleInboundFrame(_ frame: Data, via transport: TransportSelector.Transport) async {
        if let control = try? openAndDecodeControl(frame) {
            handleControlFrame(control)
            return
        }
        await onFrame?(frame)
    }

    /// Attempts to open a frame and decode it as a ControlFrame.
    /// Returns nil if the frame is not a valid control frame.
    private func openAndDecodeControl(_ frame: Data) throws -> ControlFrame? {
        // Must be at least header size to even try
        guard frame.count >= FrameCodec.headerByteCount + FrameCodec.tagByteCount else {
            return nil
        }
        let header = try FrameCodec.readHeader(frame)
        guard header.eventClass == ControlEventClass.control else {
            return nil
        }
        let plaintext = try FrameCodec.open(
            frame: frame,
            key: established.kPair,
            pairingID: established.pairingID,
            expectedDirection: established.openDirection
        )
        return ControlFrame.decode(plaintext)
    }

    private func handleControlFrame(_ control: ControlFrame) {
        switch control {
        case .reset:
            // The Host re-based its seq space (restart/wrap, §5.7). Clear our
            // inbound high-water mark so the snapshot that follows is accepted
            // rather than dropped as a replay, and tell the model to reset its
            // own FrameLink to match.
            lastInboundSeq = nil
            if let onReset { Task { await onReset() } }
        case .heartbeat, .resumeAck, .resume:
            // Keepalive / informational / not-expected-inbound — no action.
            // The real catch-up (replaying missed events) happens on the Mac.
            break
        }
    }

    /// Sends a RESUME (since=N) control frame over the best available transport
    /// on every (re)connect. The Host's catch-up is RESUME-driven (it does not
    /// snapshot on bare connect), so this must fire even when we have received
    /// nothing yet: `since` is the companion's inbound high-water mark, or 0
    /// when it has none — in which case the Host replies with a full snapshot
    /// rather than an outbox delta (§5.7).
    private func sendResume() async {
        await transmitResume()
        // A transport can report "connected" a beat before it can actually carry
        // bytes — a websocket mid-handshake, or a LAN socket that flips
        // ready→drop — silently swallowing this frame (sends are best-effort;
        // errors are dropped). One delayed re-send closes that race cheaply: an
        // extra RESUME only triggers an idempotent re-replay the companion
        // de-dupes by seq. (It is self-healing on the next reconnect regardless;
        // this just shortens a blank first-connect window.)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            await self?.retransmitResumeIfRunning()
        }
    }

    private func retransmitResumeIfRunning() async {
        guard isRunning else { return }
        await transmitResume()
    }

    /// Seals a RESUME(since=N) with the current inbound high-water mark and sends
    /// it over the best transport. `since` is 0 when nothing has been received
    /// yet — the Host then replies with a full snapshot rather than a delta.
    private func transmitResume() async {
        let since = lastInboundSeq ?? 0
        do {
            var link = FrameLink(pairing: established)
            let wireFrame = try link.sealControl(.resume(since: since))
            await sendOverBestTransport(wireFrame)
        } catch {
            // Failed to seal RESUME — skip silently.
        }
    }

    // MARK: - Notifications

    private func notifyTransportChange() {
        let chosen = selector.chosenTransport
        Task { await onTransportChange?(chosen) }
    }
}
#endif
