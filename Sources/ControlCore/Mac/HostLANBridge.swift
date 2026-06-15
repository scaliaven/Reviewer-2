#if os(macOS)
import Foundation

/// The Host's live replication engine: the real, over-a-socket replacement for
/// the demo `LoopbackHost`.
///
/// It drives a Host-side `FrameLink` over one or both transport legs — the
/// Bonjour LAN leg (`LANSocketServer`) and, when a relay is configured, the
/// off-LAN Hub leg (`HubFrameTransport`, docs/design/pairing.md §5.5 path 2).
/// Outbound, it seals Host→Companion `ControlEvent`s ONCE and fans the identical
/// sealed bytes out to every live leg; inbound, it opens Companion→Host frames
/// and — for a resolved approval/choice — surfaces the decision to the app
/// (`onDecision`) AND echoes the resolved state straight back, because the Mac
/// is the source of truth and the companion's mirror only clears once the Host
/// confirms (protocol invariant #2, the same convergence rule `LoopbackHost`
/// modelled).
///
/// **One seq engine, one outbox — shared across legs.** Both legs reuse the
/// single `host` FrameLink and the single `outbox`, so per-Pairing seq stays
/// monotonic no matter which leg delivered a frame (§5.4/§5.7) and a companion
/// can see frames over LAN, then resume over Hub, and get a correct delta. A
/// second FrameLink per leg would fork the seq space and silently drop events.
///
/// **Ordering matters.** The companion's `FrameLink` advances one reducer and
/// drops any frame whose `seq` ≤ the last accepted (replay protection), and the
/// reducer ignores an `approval_requested` for a session it hasn't seen
/// `session_started` for yet. So replication frames MUST be sealed in the same
/// causal order the Host's source-of-truth ledger applied them. If each event
/// were fanned out into its own unstructured `Task`, those tasks would race on
/// this actor and assign `seq` out of order — silently dropping events on the
/// companion. To prevent that, every outbound item flows through ONE serial
/// queue (`outbound`) drained by a single task: `seal`-order == enqueue-order.
/// Callers enqueue synchronously via `replicate` (a non-isolated, thread-safe
/// yield), preserving the order the listener observed events in.
///
/// What this type is NOT: it is not the source of truth. The Mac's
/// `MacSessionMonitor` (fed by the local hook socket) owns session state; this
/// bridge only carries it to the phone and carries decisions back. Its own
/// `FrameLink.ledger` mirror is a side effect of `ingest` (needed for the seq
/// high-water mark) and is otherwise unused.
public actor HostLANBridge {

    /// Which transport a frame arrived on / should be sent to. The Host fans
    /// LIVE events out to all live legs, but replies to a RESUME on the leg it
    /// arrived on (so a phone resuming over Hub while LAN is also up doesn't get
    /// a duplicate snapshot).
    private enum Leg: Sendable { case lan, hub }

    /// One unit of outbound work, drained in strict FIFO order.
    private enum Outbound: Sendable {
        /// A session event to seal Host→Companion (live, echo, or snapshot).
        case event(ControlEvent, Date)
        /// The LAN companion's socket became ready: mark the leg connected so
        /// live events start flowing. Catch-up is NOT done here — it is driven
        /// by the companion's RESUME, which it always sends on (re)connect.
        case lanConnected
        /// The LAN companion dropped: stop *sending* live events to it until it
        /// returns. Events keep sealing into the outbox so a later RESUME can
        /// replay them.
        case lanGone
        /// The Hub websocket became ready (relay leg up).
        case hubConnected
        /// The Hub websocket dropped (relay leg down).
        case hubGone
        /// The companion asked to resume from `since` (§5.7) over `via`: replay
        /// exactly the frames it missed (`seq > since`) from the outbox, or fall
        /// back to a full snapshot when `since == 0` or the gap predates the
        /// outbox — sent back on the originating leg only.
        case resume(since: UInt64, via: Leg)
    }

    private let server: LANSocketServer
    /// The Host end of the pairing — the crypto + sequence engine. Its ledger
    /// mirror is incidental (see type doc); the seq counters are what matter.
    private var host: FrameLink
    /// Envelope-id counter for sealed frames (host-originated + echoes).
    private var envelopeCounter: Int = 0
    /// Clock for echo envelope timestamps. Injectable so tests are
    /// deterministic; the reducer itself never reads a clock (§5.5).
    private let now: @Sendable () -> Date

    /// The serial outbound queue + its thread-safe continuation. `let` and
    /// `Sendable`, so the non-isolated `replicate`/signal methods can `yield`
    /// from any thread while the single `drain()` task consumes in order.
    private let outbound: AsyncStream<Outbound>
    private let outboundContinuation: AsyncStream<Outbound>.Continuation

    /// Per-leg connection state. Touched ONLY by the drain task, so neither
    /// needs extra synchronisation. `lanConnected || hubConnected` means at
    /// least one leg can carry a live frame right now.
    private var lanConnected = false
    private var hubConnected = false

    /// A bounded ring of the most recent sealed Host→Companion *app* frames,
    /// keyed by their outbound `seq`. A reconnecting companion's RESUME
    /// (since=N) replays exactly the entries with `seq > N` (§5.7), so a short
    /// drop costs a delta, not a full re-sync — and an event sealed while no
    /// leg was attached is recovered here rather than lost. Control frames
    /// (heartbeat/resumeAck) are NOT recorded — they are never replayed. Capped
    /// so a long-lived host with an absent companion can't grow it without
    /// bound; if a RESUME's gap predates the oldest retained frame, the host
    /// re-sends a full snapshot instead (the §5.7 RESET / need_full_sync
    /// fallback). Touched ONLY by the drain task.
    private var outbox: [(seq: UInt64, frame: Data)] = []
    private let maxOutboxFrames = 512

    // MARK: - Hub (relay) leg

    /// Builds a fresh Hub transport for each (re)connect, or `nil` when no relay
    /// is configured. When `nil` the Hub leg is NEVER constructed and the relay
    /// is never dialed — the enforcement point for invariant #5 (local-first):
    /// an empty/missing `hubURL` keeps the Mac LAN-only, working with the
    /// internet down.
    private let hubFactory: (@Sendable () -> HubFrameTransport)?
    /// The live Hub transport, or `nil` when disconnected/disabled. Touched only
    /// on the actor.
    private var hub: HubFrameTransport?
    /// Exponential-backoff delay for the next Hub reconnect (1s → 30s cap).
    private var hubBackoffMs: Int = 1_000
    /// The pending reconnect timer, cancelled on `stop()`.
    private var hubReconnectTask: Task<Void, Never>?
    /// Set by `stop()` so a late `onClose`/reconnect can't resurrect the leg.
    private var stopped = false

    /// Produces a snapshot of the current ledger as a replayable event burst.
    /// Returning events (rather than calling back into the bridge) keeps the
    /// app's source-of-truth ledger out of this actor and avoids a
    /// bridge→closure→bridge retain cycle.
    private var snapshotProvider: (@Sendable () async -> [(event: ControlEvent, at: Date)])?
    private var onDecision: (@Sendable (ControlEvent) async -> Void)?

    /// Off-by-default user-wake side channel (notify-nudge,
    /// `docs/design/notify-nudge.md`). `nil` ⇒ the feature is a no-op. A
    /// **read-only** consumer of drained events: it never seals, never touches
    /// the seq/outbox path, and fires its own detached, fail-open POST — so it
    /// cannot perturb the ordering the drain exists to protect (§4). Hot-swapped
    /// via `setNudgeCoordinator` so a Settings toggle doesn't restart the legs.
    /// Touched only on the actor (drain task + the setter).
    private var nudgeCoordinator: NudgeCoordinator?

    public init(
        pairing: EstablishedPairing,
        ledger: SessionLedger = SessionLedger(),
        advertiseBonjour: Bool = true,
        hubURL: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        hubTransportFactory: (@Sendable () -> HubFrameTransport)? = nil,
        nudgeCoordinator: NudgeCoordinator? = nil
    ) {
        self.nudgeCoordinator = nudgeCoordinator
        precondition(pairing.side == .host, "HostLANBridge must be driven by the Host side of a pairing")
        self.server = LANSocketServer(roomID: pairing.roomID, advertiseBonjour: advertiseBonjour)
        self.host = FrameLink(pairing: pairing, ledger: ledger)
        self.now = now
        let (stream, continuation) = AsyncStream.makeStream(of: Outbound.self)
        self.outbound = stream
        self.outboundContinuation = continuation

        // Tests inject a transport directly; production derives a real-client
        // factory from `hubURL`. Either being present lights the Hub leg; both
        // absent keeps it dark (invariant #5).
        if let hubTransportFactory {
            self.hubFactory = hubTransportFactory
        } else if let hubURL {
            let roomID = pairing.roomID
            let token = pairing.token
            self.hubFactory = { HostHubSocketClient(baseURL: hubURL, roomID: roomID, token: token) }
        } else {
            self.hubFactory = nil
        }
    }

    /// Whether a relay leg is configured (for tests / diagnostics). `false`
    /// guarantees the Hub is never dialed — invariant #5.
    public var hubLegEnabled: Bool { hubFactory != nil }

    /// Hot-swaps the notify-nudge coordinator (or clears it with `nil`) without
    /// restarting the transport legs — used when the user toggles the feature in
    /// Settings (`docs/design/notify-nudge.md` §6). Off by default; `nil` ⇒ the
    /// feature stays a no-op. Actor-isolated, so it can't race the drain.
    public func setNudgeCoordinator(_ coordinator: NudgeCoordinator?) {
        self.nudgeCoordinator = coordinator
    }

    // MARK: - Lifecycle

    /// Starts the LAN listener, the serial outbound drain, and — when a relay is
    /// configured — the Hub leg.
    ///
    /// - Parameters:
    ///   - snapshot: asked for a replayable event burst when a companion
    ///     RESUMEs from `since == 0` (a fresh phone) or from a gap older than
    ///     the outbox can cover. The app builds it from the current ledger so a
    ///     freshly-attached phone sees existing sessions; a short reconnect
    ///     instead replays the exact missed delta from the outbox without
    ///     calling this. The bridge replays the returned burst itself (the
    ///     closure must NOT capture the bridge).
    ///   - onDecision: fired with each resolved approval/choice the companion
    ///     sends. The app maps it to a hook directive (resolving the parked
    ///     listener thread) and applies it to the source-of-truth ledger.
    public func start(
        snapshot: @escaping @Sendable () async -> [(event: ControlEvent, at: Date)] = { [] },
        onDecision: @escaping @Sendable (ControlEvent) async -> Void
    ) async throws {
        self.snapshotProvider = snapshot
        self.onDecision = onDecision
        // Single consumer: guarantees seal-order == enqueue-order.
        Task { await self.drain() }
        try await server.start(
            onConnect: { [weak self] in self?.signalLANConnected() },
            onFrame: { [weak self] frame in await self?.handleInbound(frame, from: .lan) },
            onClose: { [weak self] _ in self?.signalLANGone() }
        )
        // The LAN listener bound successfully; bring up the Hub leg too (no-op
        // when no relay is configured). A Hub failure must NOT fail `start` —
        // the LAN leg is already serving — so reconnect handles it internally.
        if hubFactory != nil { await connectHub() }
    }

    public func stop() async {
        stopped = true
        hubReconnectTask?.cancel()
        hubReconnectTask = nil
        await hub?.disconnect()
        hub = nil
        await server.stop()
        outboundContinuation.finish()      // ends the drain loop, releasing it
        snapshotProvider = nil
        onDecision = nil
    }

    /// The bound TCP port (after the listener is ready), for direct-connect
    /// tests. `nil` if the listener never bound.
    public func boundPort() async -> UInt16? {
        await server.port()
    }

    // MARK: - Hub leg connect / reconnect

    /// Opens the Hub websocket and wires its receive loop into the SAME inbound
    /// path the LAN leg uses, so a decision arriving over the relay reaches the
    /// same `onDecision`/echo. The Host does NOT send a RESUME here — it is the
    /// resume *server*; it waits for the companion's RESUME (the iPhone sends one
    /// on every Hub (re)connect) and serves it from the shared outbox.
    private func connectHub() async {
        guard let factory = hubFactory, !stopped else { return }
        let client = factory()
        do {
            try await client.connect(
                onFrame: { [weak self] frame in await self?.handleInbound(frame, from: .hub) },
                onClose: { [weak self] _ in await self?.onHubClosed() }
            )
            hub = client
            hubBackoffMs = 1_000               // healthy connect resets backoff
            signalHubConnected()
        } catch {
            hub = nil
            scheduleHubReconnect()
        }
    }

    private func onHubClosed() async {
        hub = nil
        signalHubGone()
        scheduleHubReconnect()
    }

    /// Schedules a single backoff'd reconnect (1s → 30s cap), unless stopped.
    private func scheduleHubReconnect() {
        guard hubFactory != nil, !stopped else { return }
        let delay = hubBackoffMs
        hubBackoffMs = min(hubBackoffMs * 2, 30_000)
        hubReconnectTask?.cancel()
        hubReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            if Task.isCancelled { return }
            await self?.connectHub()
        }
    }

    // MARK: - Outbound (enqueue side — thread-safe, order-preserving)

    /// Enqueues one `ControlEvent` for Host→Companion replication. Non-isolated
    /// and synchronous: it only `yield`s onto the serial queue, so callers
    /// (the hook-listener path, the local-answer path) can hand events over in
    /// the exact order the source-of-truth ledger applied them, with no actor
    /// hop and no risk of reordering. The actual seal + send happens later in
    /// `drain`, in this same order.
    public nonisolated func replicate(_ event: ControlEvent, at timestamp: Date) {
        outboundContinuation.yield(.event(event, timestamp))
    }

    private nonisolated func signalLANConnected() {
        outboundContinuation.yield(.lanConnected)
    }

    private nonisolated func signalLANGone() {
        outboundContinuation.yield(.lanGone)
    }

    private nonisolated func signalHubConnected() {
        outboundContinuation.yield(.hubConnected)
    }

    private nonisolated func signalHubGone() {
        outboundContinuation.yield(.hubGone)
    }

    // MARK: - Outbound (drain side — single consumer)

    private func drain() async {
        for await item in outbound {
            switch item {
            case .lanConnected:
                lanConnected = true
                await noteNudgeConnectivity()
            case .lanGone:
                lanConnected = false
                await noteNudgeConnectivity()
            case .hubConnected:
                hubConnected = true
                await noteNudgeConnectivity()
            case .hubGone:
                hubConnected = false
                await noteNudgeConnectivity()
            case let .event(event, timestamp):
                // Always seal + retain in the outbox (so a RESUME can replay it
                // and a sub-`.ready` send can't lose it); fan the SAME bytes out
                // to every live leg.
                if let frame = sealAndRecord(event, at: timestamp) {
                    await sendToPeer(frame)
                }
                // notify-nudge (§4): when NO leg can carry this live, buzz the
                // user out-of-band. Strictly read-only and AFTER the seal/send —
                // it can't reorder or drop a frame. Unstructured Task so the
                // serial drain never suspends on the actor hop or the POST
                // (invariant #1, fail-open). No-op when the feature is off.
                if !lanConnected, !hubConnected, let nudgeCoordinator {
                    Task { await nudgeCoordinator.consider(event) }
                }
            case let .resume(since, via):
                // A RESUME arrives over a live socket, so that leg is connected.
                markConnected(via)
                await noteNudgeConnectivity()
                await replayForResume(since: since, to: via)
            }
        }
    }

    /// Reports current Companion reachability (any leg up = connected) to the
    /// notify-nudge coordinator so its ">10 s disconnected" debounce can suppress
    /// a transient-blip buzz (`docs/design/notify-nudge.md` §8). Called only from
    /// the drain task, so the leg bools are read consistently, and `await`ed
    /// (not detached) so a disconnect is recorded *before* any later `.event`
    /// consults it — a trivial actor hop, no I/O. No-op when the feature is off.
    private func noteNudgeConnectivity() async {
        guard let nudgeCoordinator else { return }
        await nudgeCoordinator.noteCompanion(connected: lanConnected || hubConnected, at: now())
    }

    /// Writes the same sealed bytes to every leg that currently has a live
    /// connection. Used for LIVE events + echoes. A companion that sees a frame
    /// twice (both legs up) de-dups by `seq`, so double-send is safe.
    private func sendToPeer(_ frame: Data) async {
        if lanConnected { await server.send(frame: frame) }
        if hubConnected { try? await hub?.send(frame: frame) }
    }

    /// Writes one frame to a single leg — the RESUME/snapshot/RESET reply path,
    /// so a resume over one leg can't spam a duplicate snapshot down the other.
    private func sendVia(_ leg: Leg, _ frame: Data) async {
        switch leg {
        case .lan: if lanConnected { await server.send(frame: frame) }
        case .hub: if hubConnected { try? await hub?.send(frame: frame) }
        }
    }

    private func markConnected(_ leg: Leg) {
        switch leg {
        case .lan: lanConnected = true
        case .hub: hubConnected = true
        }
    }

    /// Seals one event Host→Companion and retains it in the outbox, returning
    /// the sealed frame for the caller to route (fan-out for live events,
    /// single-leg for resume replay). Retaining unconditionally is what makes
    /// the outbox a true store-and-forward buffer.
    private func sealAndRecord(_ event: ControlEvent, at timestamp: Date) -> Data? {
        let seq = host.nextOutboundSeq
        guard let frame = try? host.seal(event, at: timestamp, envelopeID: nextEnvelopeID()) else { return nil }
        record(seq: seq, frame: frame)
        return frame
    }

    /// Appends a sealed app frame to the outbox, evicting the oldest entries
    /// past the cap (a ring buffer; FIFO eviction preserves the newest tail,
    /// which is what a near-current companion needs to resume).
    private func record(seq: UInt64, frame: Data) {
        outbox.append((seq: seq, frame: frame))
        if outbox.count > maxOutboxFrames {
            outbox.removeFirst(outbox.count - maxOutboxFrames)
        }
    }

    /// Serves a companion's RESUME (§5.7) over the leg it arrived on. Replays
    /// exactly the frames it missed from the outbox; falls back to a full
    /// snapshot re-send when the request is a fresh `since == 0` or the gap
    /// predates the retained tail. Closes with a `resumeAck` carrying the last
    /// app seq so the companion knows the catch-up stream is complete.
    private func replayForResume(since: UInt64, to leg: Leg) async {
        if since != 0 && outboxCanCover(since: since) {
            // Short reconnect: replay the exact missed delta, byte-for-byte
            // (original seq preserved — no re-seal), in order, on this leg only.
            for entry in outbox where entry.seq > since {
                await sendVia(leg, entry.frame)
            }
        } else {
            // Fresh phone (`since == 0`), an evicted gap, or a companion whose
            // watermark sits at/beyond our own next seq. That last case means our
            // seq space was re-based by a restart (a fresh FrameLink starts at 0)
            // or wrapped: every snapshot frame we seal now would carry a seq
            // BELOW the companion's `lastInboundSeq`, so its replay guard would
            // silently drop the whole snapshot. RESET it first (§5.7) — clearing
            // the stale outbox and re-basing our own counters — so the snapshot
            // lands instead of being dropped.
            if since != 0 && since >= host.nextOutboundSeq {
                outbox.removeAll()
                host.reset()
                await sendVia(leg, sealedReset())
            }
            let burst = await snapshotProvider?() ?? []
            for entry in burst {
                if let frame = sealAndRecord(entry.event, at: entry.at) {
                    await sendVia(leg, frame)
                }
            }
        }
        await sendVia(leg, sealedResumeAck())
    }

    /// Whether the outbox still holds every frame a companion at `since` needs.
    /// `since > newest` means the companion claims a seq beyond anything we hold
    /// — only possible after our seq space was re-based (restart) or wrapped — so
    /// it is NOT coverable by a delta and routes to the RESET+snapshot path.
    private func outboxCanCover(since: UInt64) -> Bool {
        guard let newest = outbox.last?.seq else { return false }
        if since > newest { return false }   // companion ahead of us — seq space re-based
        if since == newest { return true }   // fully current — nothing missed
        guard let oldest = outbox.first?.seq else { return false }
        return oldest <= since &+ 1
    }

    /// Seals a `reset` control frame (§5.7), telling the companion to clear its
    /// inbound watermark so it accepts our re-based, fresh-seq frames. Returns an
    /// empty `Data` only if sealing fails (unreachable with a valid pairing);
    /// `sendVia` then writes nothing meaningful, never crashing.
    private func sealedReset() -> Data {
        (try? host.sealControl(.reset)) ?? Data()
    }

    /// Seals a `resumeAck(lastSeq:)` control frame (not recorded in the outbox —
    /// control frames are never replayed). `lastSeq` is the newest app seq the
    /// companion can expect, or 0 when nothing has been sealed yet.
    private func sealedResumeAck() -> Data {
        let lastSeq = outbox.last?.seq ?? 0
        return (try? host.sealControl(.resumeAck(lastSeq: lastSeq))) ?? Data()
    }

    // MARK: - Inbound handling

    /// Processes one inbound wire frame from the companion, arriving on `leg`.
    private func handleInbound(_ frame: Data, from leg: Leg) async {
        // Control frames (event_class 0x01) are transport-level, not session
        // events — peel them off before `FrameLink.ingest`, which only knows
        // how to open `HookEnvelope` event frames.
        if let control = openControl(frame) {
            await handleControl(control, from: leg)
            return
        }
        // Application frame: open + apply through the Host FrameLink.
        let outcome: FrameLink.Inbound
        do {
            outcome = try host.ingest(frame)
        } catch {
            // Tampered / wrong-direction / malformed → no plaintext, drop it
            // (invariant #4: the relay/LAN never coerces us into leaking).
            return
        }
        guard case let .applied(event) = outcome else { return }
        switch event {
        case .approvalResolved, .choiceResolved:
            // Echo the resolution back so the companion mirror converges
            // (invariant #2) — via the same serial queue, fanned out to every
            // live leg — then hand it to the app to gate the agent.
            replicate(event, at: now())
            await onDecision?(event)
        default:
            // The companion should only originate decisions; ignore anything
            // else rather than trust a leaf to author session state.
            break
        }
    }

    private func handleControl(_ control: ControlFrame, from leg: Leg) async {
        switch control {
        case let .resume(since):
            // A reconnecting companion wants the events it missed. Route the
            // request through the serial queue (not handled inline) so the
            // replay stays ordered against any live events the drain is already
            // sealing — `replayForResume` then sends the exact `seq > since`
            // delta from the outbox, or a full snapshot if it can't cover, on
            // the leg the RESUME arrived on.
            outboundContinuation.yield(.resume(since: since, via: leg))
        case .heartbeat, .resumeAck, .reset:
            // Keepalive / informational — no action needed on the Host for v1.
            break
        }
    }

    /// Opens a frame ONLY if it is a control frame (event_class 0x01),
    /// returning the decoded `ControlFrame`; `nil` for application frames or
    /// anything that fails to open. Mirrors the companion's
    /// `TransportManager.openAndDecodeControl` so both ends agree on the split.
    private func openControl(_ frame: Data) -> ControlFrame? {
        guard frame.count >= FrameCodec.headerByteCount + FrameCodec.tagByteCount else { return nil }
        guard let header = try? FrameCodec.readHeader(frame),
              header.eventClass == ControlEventClass.control else { return nil }
        guard let plaintext = try? FrameCodec.open(
            frame: frame,
            key: host.pairing.kPair,
            pairingID: host.pairing.pairingID,
            expectedDirection: host.pairing.openDirection
        ) else { return nil }
        return ControlFrame.decode(plaintext)
    }

    private func nextEnvelopeID() -> String {
        envelopeCounter += 1
        return "host-lan-\(envelopeCounter)"
    }
}
#endif
