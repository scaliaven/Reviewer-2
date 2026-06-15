#if os(macOS)
import Foundation
import Network
import Testing
import CryptoKit
@testable import ControlCore

/// End-to-end tests for the Mac Host's **Hub (relay) leg** — the off-LAN
/// counterpart to `LANSocketServerTests`. The relay itself is a TypeScript
/// Worker tested separately (`relay/test`), so here the Hub websocket is
/// replaced by an in-memory `HubFrameTransport` (`LoopbackHub`): it carries the
/// exact `FrameCodec` wire bytes a real relay would forward, with no socket.
///
/// What these prove, beyond the LAN suite: a decision arriving over the Hub
/// reaches the SAME `onDecision`/echo path; a RESUME over the Hub is served from
/// the SAME shared outbox (so seq stays single-sourced across legs); a live
/// event fans out byte-for-byte to BOTH legs when both are up (sealed once); and
/// a missing/empty relay URL never lights the leg (invariant #5).
@Suite("Host Hub (relay) bridge")
struct HostHubBridgeTests {

    // MARK: - Shared pairing material (mirrors LANSocketServerTests / FrameLinkTests)

    static let kPair = SymmetricKey(data: Data((0..<32).map { UInt8(($0 * 9 + 1) & 0xff) }))
    static let pairingID = "pair-lan-0001"
    static let roomID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func pairing(_ side: PairingSide) -> EstablishedPairing {
        EstablishedPairing(
            pairingID: pairingID, roomID: roomID, kPair: kPair,
            fingerprint: Data([0x09, 0x5b, 0x90, 0xeb, 0x6b, 0x86]),
            fingerprintWords: ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"],
            token: "tok-\(side.rawValue)", side: side)
    }

    static func sid(_ local: String) -> SessionIdentity {
        SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: local)
    }

    static func started(_ id: SessionIdentity) -> ControlEvent {
        .sessionStarted(SessionStartedPayload(
            sessionID: id, agent: .claudeCode, title: "build agent",
            summary: "", initialStage: .running))
    }

    static func approvalRequested(_ id: SessionIdentity, _ approvalID: String) -> ControlEvent {
        .approvalRequested(ApprovalRequestPayload(
            sessionID: id, approvalID: approvalID,
            prompt: ApprovalPrompt(
                title: "Run shell command",
                summary: "wants to run `rm -rf build/`",
                affectedPath: "build/",
                primaryLabel: "Allow once", secondaryLabel: "Deny")))
    }

    /// A companion→host RESUME(since=N), sealed by a throwaway companion
    /// FrameLink exactly as the real `TransportManager` does on (re)connect.
    static func resumeFrame(since: UInt64) throws -> Data {
        var link = FrameLink(pairing: pairing(.companion))
        return try link.sealControl(.resume(since: since))
    }

    // MARK: - 1. The decision round-trip over the Hub leg

    /// The Host replicates a session + pending approval to the companion over the
    /// Hub, the companion answers, and the Host surfaces the decision via
    /// `onDecision` AND echoes it back so the companion mirror clears — the same
    /// convergence the LAN leg provides, proving the decision path is shared.
    @Test(.timeLimit(.minutes(1)))
    func hubReplicatesLiveApprovalRoundTrip() async throws {
        let loopback = LoopbackHub()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            hubTransportFactory: { loopback })
        let collector = DecisionCollector()
        let connected = ReadySignal()
        try await bridge.start(
            snapshot: { await connected.signal(); return [] },
            onDecision: { event in await collector.record(event) })
        defer { Task { await bridge.stop() } }

        // The companion RESUMEs from 0 over the Hub; the (empty) snapshot fires,
        // signalling catch-up is done and the leg is live.
        await loopback.deliverToHost(try Self.resumeFrame(since: 0))
        await connected.wait()

        // 1. Host replicates a session + its pending approval over the Hub leg.
        let id = Self.sid("S1")
        bridge.replicate(Self.started(id), at: Self.t0)
        bridge.replicate(Self.approvalRequested(id, "ap-1"), at: Self.t0.addingTimeInterval(1))

        // 2. The companion ingests both frames.
        var companion = FrameLink(pairing: Self.pairing(.companion))
        #expect(try companion.ingest(try await loopback.nextAppFrame()) == .applied(Self.started(id)))
        #expect(try companion.ingest(try await loopback.nextAppFrame()) == .applied(Self.approvalRequested(id, "ap-1")))
        #expect(companion.ledger.records[id]?.stage == .awaitingApproval)

        // 3. The user taps Allow on the phone: seal the decision, send it back.
        let decision = ControlEvent.approvalResolved(ApprovalResolvedPayload(
            sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
        let decisionFrame = try companion.seal(decision, at: Self.t0.addingTimeInterval(2), envelopeID: "d1")
        await loopback.deliverToHost(decisionFrame)

        // 4. The Host bridge surfaces the decision to the app...
        #expect(try await collector.waitForFirst() == decision)

        // 5. ...and echoes the resolved state back; the companion mirror clears.
        #expect(try companion.ingest(try await loopback.nextAppFrame()) == .applied(decision))
        #expect(companion.ledger.records[id]?.pendingApprovalID == nil)
        #expect(companion.ledger.records[id]?.stage == .running)
    }

    // MARK: - 2. RESUME over the Hub replays the exact delta from the shared outbox

    /// A companion that saw the first events over the Hub, dropped, and
    /// reconnected gets EXACTLY the frame it missed replayed from the host's one
    /// outbox — byte-for-byte, original `seq`. The missed event is replicated
    /// while the Hub is down, so it can ONLY have reached the companion via the
    /// outbox: the snapshot provider returns nothing, so a wrong path delivers no
    /// app frame at all and the read times out.
    @Test(.timeLimit(.minutes(1)))
    func hubResumeReplaysExactDeltaFromSharedOutbox() async throws {
        let loopback = LoopbackHub()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            hubTransportFactory: { loopback })
        let firstReady = ReadySignal()
        try await bridge.start(
            snapshot: { await firstReady.signal(); return [] },
            onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        await loopback.deliverToHost(try Self.resumeFrame(since: 0))
        await firstReady.wait()

        // Host replicates two live events; the companion ingests both, recording
        // its high-water mark.
        let s4 = Self.sid("S4")
        let s5 = Self.sid("S5")
        bridge.replicate(Self.started(s4), at: Self.t0)
        bridge.replicate(Self.approvalRequested(s4, "ap-1"), at: Self.t0)

        var companion = FrameLink(pairing: Self.pairing(.companion))
        #expect(try companion.ingest(try await loopback.nextAppFrame()) == .applied(Self.started(s4)))
        #expect(try companion.ingest(try await loopback.nextAppFrame()) == .applied(Self.approvalRequested(s4, "ap-1")))
        let resumeSince = companion.lastInboundSeq!

        // The Hub drops; the next event is replicated while it's down, so it is
        // only ever recorded in the outbox (never sent live).
        await loopback.drop()
        bridge.replicate(Self.started(s5), at: Self.t0)

        // The companion reconnects (the bridge auto-reconnects after backoff) and
        // RESUMEs from its watermark; the buffered RESUME is flushed on reconnect.
        await loopback.deliverToHost(try Self.resumeFrame(since: resumeSince))

        let replayed = try await loopback.nextAppFrame(timeoutMs: 10_000)
        // Proof #1: original seq preserved (= the immediate next after what the
        // companion last saw), not a re-sealed snapshot seq.
        #expect(try FrameCodec.readHeader(replayed).seq == resumeSince &+ 1)
        // Proof #2: it decodes to precisely the missed event; the mirror converges.
        #expect(try companion.ingest(replayed) == .applied(Self.started(s5)))
    }

    // MARK: - 3. Invariant #5 — an absent relay URL never lights the leg

    @Test
    func nilHubURLNeverDialsRelay() async throws {
        // Constructed the production way with no relay: the Hub leg is disabled,
        // so the relay can never be dialed (local-first / internet-down safe).
        let lanOnly = HostLANBridge(pairing: Self.pairing(.host), advertiseBonjour: false, hubURL: nil)
        #expect(await lanOnly.hubLegEnabled == false)

        // It still serves the LAN leg.
        try await lanOnly.start(onDecision: { _ in })
        #expect(await lanOnly.boundPort() != nil)
        await lanOnly.stop()

        // Positive control: a configured relay URL DOES enable the leg.
        let withRelay = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false,
            hubURL: URL(string: "https://relay.example.workers.dev")!)
        #expect(await withRelay.hubLegEnabled == true)
    }

    // MARK: - 4. A live event fans out byte-for-byte to BOTH legs (sealed once)

    /// With both LAN and Hub connected, one replicated event reaches both legs as
    /// the IDENTICAL sealed bytes (same seq) — proving it is sealed once and
    /// fanned out, not re-sealed per leg (which would fork the seq space).
    @Test(.timeLimit(.minutes(1)))
    func liveEventFansOutToBothLiveLegs() async throws {
        let loopback = LoopbackHub()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            hubTransportFactory: { loopback })
        // The snapshot provider is asked once per RESUME(0) — once per leg — so
        // its count is a deterministic "both legs caught up" signal.
        let caughtUp = Counter()
        try await bridge.start(
            snapshot: { await caughtUp.bump(); return [] },
            onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }
        let lan = RawLANClient(port: port)
        try await lan.connect()
        lan.send(try Self.resumeFrame(since: 0))                 // LAN leg up
        await loopback.deliverToHost(try Self.resumeFrame(since: 0))  // Hub leg up
        defer { lan.close() }
        await caughtUp.wait(forAtLeast: 2)

        // One live event → both legs.
        let id = Self.sid("S7")
        bridge.replicate(Self.started(id), at: Self.t0)

        let lanFrame = try await lan.nextAppFrame()
        let hubFrame = try await loopback.nextAppFrame()
        // Byte-for-byte identical ⇒ one seal, fanned out (same seq, same nonce,
        // same ciphertext). A per-leg re-seal would differ in seq and/or nonce.
        #expect(lanFrame == hubFrame)
        var companion = FrameLink(pairing: Self.pairing(.companion))
        #expect(try companion.ingest(lanFrame) == .applied(Self.started(id)))
    }
}

// MARK: - In-memory Hub transport

private enum HubTestError: Error { case timeout }

/// An in-memory `HubFrameTransport` standing in for the relay websocket. Frames
/// the bridge `send`s (host→companion) are queued for the test to read; the test
/// injects companion→host frames via `deliverToHost`, routed to the bridge's
/// `onFrame` just as the relay would. `drop()` simulates the socket closing so
/// the bridge schedules a reconnect; `deliverToHost` while disconnected buffers
/// until the next connect (mirroring the relay's outbox flush on resume).
private actor LoopbackHub: HubFrameTransport {
    private var onFrame: (@Sendable (Data) async -> Void)?
    private var onClose: (@Sendable (String) async -> Void)?
    private var toCompanion: [Data] = []
    private var frameWaiter: CheckedContinuation<Data, Error>?
    private var pendingToHost: [Data] = []
    private(set) var connectCount = 0

    func connect(
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) async throws {
        self.onFrame = onFrame
        self.onClose = onClose
        connectCount += 1
        let pending = pendingToHost
        pendingToHost = []
        for frame in pending { await onFrame(frame) }
    }

    func send(frame: Data) async throws {
        if let waiter = frameWaiter {
            frameWaiter = nil
            waiter.resume(returning: frame)
        } else {
            toCompanion.append(frame)
        }
    }

    func disconnect() {
        onFrame = nil
    }

    /// Simulate the relay socket dropping: fire the bridge's `onClose` so it
    /// schedules a reconnect. Buffered host→companion deliveries survive.
    func drop() async {
        let close = onClose
        onFrame = nil
        await close?("dropped")
    }

    /// Inject a companion→host frame. Buffered (and flushed on the next connect)
    /// when no receive loop is attached — the relay's resume-flush behaviour.
    func deliverToHost(_ frame: Data) async {
        if let onFrame { await onFrame(frame) } else { pendingToHost.append(frame) }
    }

    /// Read the next host→companion frame (any class).
    func nextFrame(timeoutMs: Int = 5000) async throws -> Data {
        if !toCompanion.isEmpty { return toCompanion.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            frameWaiter = continuation
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                await self.failFrameWaiter()
            }
        }
    }

    /// Like `nextFrame`, but skips control frames (event_class 0x01) the way the
    /// companion's `TransportManager` does — so a resumeAck can't masquerade as a
    /// replication frame in assertions.
    func nextAppFrame(timeoutMs: Int = 5000) async throws -> Data {
        while true {
            let frame = try await nextFrame(timeoutMs: timeoutMs)
            if let header = try? FrameCodec.readHeader(frame),
               header.eventClass == ControlEventClass.control {
                continue
            }
            return frame
        }
    }

    private func failFrameWaiter() {
        if let waiter = frameWaiter {
            frameWaiter = nil
            waiter.resume(throwing: HubTestError.timeout)
        }
    }
}

// MARK: - Test helpers (private copies — file-scoped, no clash with the LAN suite)

private enum LANTestError: Error { case timeout }

/// A monotonically increasing counter with an awaitable threshold.
private actor Counter {
    private var value = 0
    private var waiters: [(threshold: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func bump() {
        value += 1
        var remaining: [(threshold: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if value >= waiter.threshold { waiter.continuation.resume() }
            else { remaining.append(waiter) }
        }
        waiters = remaining
    }

    func wait(forAtLeast threshold: Int) async {
        if value >= threshold { return }
        await withCheckedContinuation { waiters.append((threshold, $0)) }
    }
}

/// A one-shot readiness latch: `wait()` suspends until the first `signal()`.
private actor ReadySignal {
    private var ready = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        ready = true
        if let waiter {
            self.waiter = nil
            waiter.resume()
        }
    }

    func wait() async {
        if ready { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

/// Collects decisions surfaced by the bridge, with an awaitable first-decision.
private actor DecisionCollector {
    private var events: [ControlEvent] = []
    private var waiter: CheckedContinuation<ControlEvent, Error>?

    func record(_ event: ControlEvent) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: event)
        } else {
            events.append(event)
        }
    }

    func waitForFirst(timeoutMs: Int = 5000) async throws -> ControlEvent {
        if !events.isEmpty { return events.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                await self.timeout()
            }
        }
    }

    private func timeout() {
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: LANTestError.timeout)
        }
    }
}

/// A minimal raw `NWConnection` client speaking `FrameStream` framing — an
/// independent companion-socket stand-in for the LAN leg (no shared code with
/// `LANSocketClient`). All continuation slots are guarded so each resumes once.
private final class RawLANClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "control-tower.hub-test-lan-client")
    private let lock = NSLock()
    private var decoder = FrameStream.Decoder()
    private var frames: [Data] = []
    private var frameWaiter: CheckedContinuation<Data, Error>?
    private var readyWaiter: CheckedContinuation<Void, Error>?

    init(port: UInt16) {
        connection = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp)
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); readyWaiter = continuation; lock.unlock()
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.resumeReady(nil)
                case .failed(let error): self?.resumeReady(error)
                case .cancelled: self?.resumeReady(LANTestError.timeout)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        beginReceive()
    }

    func send(_ frame: Data) {
        connection.send(
            content: FrameStream.encode(frame),
            completion: .contentProcessed { _ in })
    }

    func nextFrame(timeoutMs: Int = 5000) async throws -> Data {
        if let frame = dequeueFrame() { return frame }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            setFrameWaiter(continuation)
            queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
                self?.failFrameWaiter(LANTestError.timeout)
            }
        }
    }

    func nextAppFrame(timeoutMs: Int = 5000) async throws -> Data {
        while true {
            let frame = try await nextFrame(timeoutMs: timeoutMs)
            if let header = try? FrameCodec.readHeader(frame),
               header.eventClass == ControlEventClass.control {
                continue
            }
            return frame
        }
    }

    func close() {
        connection.cancel()
    }

    private func dequeueFrame() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return frames.isEmpty ? nil : frames.removeFirst()
    }

    private func setFrameWaiter(_ continuation: CheckedContinuation<Data, Error>) {
        lock.lock(); frameWaiter = continuation; lock.unlock()
    }

    private func resumeReady(_ error: Error?) {
        lock.lock(); let waiter = readyWaiter; readyWaiter = nil; lock.unlock()
        guard let waiter else { return }
        if let error { waiter.resume(throwing: error) } else { waiter.resume() }
    }

    private func beginReceive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if let error { self.failFrameWaiter(error); return }
            if isComplete { self.failFrameWaiter(LANTestError.timeout); return }
            self.beginReceive()
        }
    }

    private func ingest(_ chunk: Data) {
        lock.lock()
        let decoded = (try? decoder.feed(chunk)) ?? []
        frames.append(contentsOf: decoded)
        var resume: (CheckedContinuation<Data, Error>, Data)?
        if let waiter = frameWaiter, !frames.isEmpty {
            resume = (waiter, frames.removeFirst())
            frameWaiter = nil
        }
        lock.unlock()
        if let (waiter, frame) = resume { waiter.resume(returning: frame) }
    }

    private func failFrameWaiter(_ error: Error) {
        lock.lock(); let waiter = frameWaiter; frameWaiter = nil; lock.unlock()
        waiter?.resume(throwing: error)
    }
}
#endif
