#if os(macOS)
import Foundation
import Network
import Testing
import CryptoKit
@testable import ControlCore

/// End-to-end tests for the Mac LAN host (`LANSocketServer` + `HostLANBridge`)
/// driven over a **real loopback TCP socket** — the honest proof that the
/// Bonjour LAN leg carries the exact `FrameCodec`/`FrameStream` bytes the
/// companion's `LANSocketClient` expects, short of two physical devices.
///
/// Bonjour *discovery* (mDNS) is environment-dependent and not exercised here:
/// the server advertises no service (`advertiseBonjour: false`) and the test
/// client connects directly to the bound port. What this proves is the part
/// that has to be right regardless of discovery — accept, frame, seal/open,
/// the decision round-trip, and the echo that converges the companion mirror.
@Suite("LAN host server + bridge (real socket)")
struct LANSocketServerTests {

    // MARK: - Shared pairing material (mirrors FrameLinkTests)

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

    /// A companion→host RESUME(since=N) control frame, sealed with a throwaway
    /// FrameLink exactly as the real `TransportManager` does — the host's
    /// catch-up is RESUME-driven, so the test client must send this to be
    /// served a snapshot or an outbox delta.
    static func resumeFrame(since: UInt64) throws -> Data {
        var link = FrameLink(pairing: pairing(.companion))
        return try link.sealControl(.resume(since: since))
    }

    /// Decodes a Host→Companion control frame from the companion's perspective.
    static func decodeControl(_ frame: Data) throws -> ControlFrame? {
        let plaintext = try FrameCodec.open(
            frame: frame, key: kPair, pairingID: pairingID,
            expectedDirection: pairing(.companion).openDirection)
        return ControlFrame.decode(plaintext)
    }

    // MARK: - The full LAN round-trip

    @Test
    func liveApprovalRoundTripOverLoopback() async throws {
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 })
        let collector = DecisionCollector()
        // The snapshot provider doubles as a "caught up" signal: the bridge
        // calls it while serving the companion's RESUME, which is processed
        // after the connection is `.ready` AND after the leg is marked
        // connected — so awaiting it guarantees subsequent `replicate`s reach
        // the wire instead of being dropped by `send`'s ready guard.
        let connected = ReadySignal()
        try await bridge.start(
            snapshot: { await connected.signal(); return [] },
            onDecision: { event in await collector.record(event) })

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }

        let client = RawLANClient(port: port)
        try await client.connect()
        // The host catches up on RESUME (it no longer snapshots on bare
        // connect). A fresh companion resumes from 0 → the (empty) snapshot
        // closure fires, signalling readiness; a resumeAck rides back and is
        // filtered by `nextAppFrame`.
        client.send(try Self.resumeFrame(since: 0))
        defer { client.close(); Task { await bridge.stop() } }
        await connected.wait()

        // 1. Host replicates a session + its pending approval over the LAN leg.
        // `replicate` is a non-isolated, order-preserving enqueue (no await).
        let id = Self.sid("S1")
        bridge.replicate(Self.started(id), at: Self.t0)
        bridge.replicate(Self.approvalRequested(id, "ap-1"), at: Self.t0.addingTimeInterval(1))

        // 2. The companion (raw socket + its own FrameLink) ingests both frames.
        var companion = FrameLink(pairing: Self.pairing(.companion))
        let f1 = try await client.nextAppFrame()
        let f2 = try await client.nextAppFrame()
        #expect(try companion.ingest(f1) == .applied(Self.started(id)))
        #expect(try companion.ingest(f2) == .applied(Self.approvalRequested(id, "ap-1")))
        #expect(companion.ledger.records[id]?.stage == .awaitingApproval)
        #expect(companion.ledger.records[id]?.pendingApprovalID == "ap-1")

        // 3. The user taps Allow on the phone: seal the decision, send it back.
        let decision = ControlEvent.approvalResolved(ApprovalResolvedPayload(
            sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
        let decisionFrame = try companion.seal(decision, at: Self.t0.addingTimeInterval(2), envelopeID: "d1")
        client.send(decisionFrame)

        // 4. The Host bridge surfaces the decision to the app...
        let recorded = try await collector.waitForFirst()
        #expect(recorded == decision)

        // 5. ...and echoes the resolved state back; the companion mirror clears.
        let echo = try await client.nextAppFrame()
        #expect(try companion.ingest(echo) == .applied(decision))
        #expect(companion.ledger.records[id]?.pendingApprovalID == nil)
        #expect(companion.ledger.records[id]?.stage == .running)
    }

    /// A companion that attaches *after* sessions exist gets caught up by the
    /// snapshot provider — a fresh phone resuming from 0 sees the existing
    /// awaiting-approval session without any new live event.
    @Test
    func snapshotCatchesUpALateCompanion() async throws {
        let id = Self.sid("S2")
        // The app would build this from its source-of-truth ledger; here we
        // hand the bridge a fixed burst representing one awaiting session.
        let burst: [(event: ControlEvent, at: Date)] = [
            (Self.started(id), Self.t0),
            (Self.approvalRequested(id, "ap-9"), Self.t0),
        ]
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 })
        try await bridge.start(
            snapshot: { burst },
            onDecision: { _ in })

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }
        let client = RawLANClient(port: port)
        try await client.connect()
        client.send(try Self.resumeFrame(since: 0))
        defer { client.close(); Task { await bridge.stop() } }

        var companion = FrameLink(pairing: Self.pairing(.companion))
        // Resuming from 0 makes the bridge replay the snapshot: two app frames
        // arrive (the trailing resumeAck is filtered by `nextAppFrame`).
        _ = try companion.ingest(try await client.nextAppFrame())
        _ = try companion.ingest(try await client.nextAppFrame())
        #expect(companion.ledger.records[id]?.pendingApprovalID == "ap-9")
    }

    /// Regression for the connection-identity bug: a second companion (a
    /// reconnect) makes the server `adopt` a new connection and cancel the old
    /// one. The old connection's parked receive then resumes with an error —
    /// it must NOT tear down the freshly-adopted connection. We prove the new
    /// connection survives by replicating an event and seeing it arrive there.
    @Test(.timeLimit(.minutes(1)))
    func reconnectSupersedesOldConnectionWithoutTearingDownTheNewOne() async throws {
        let adopts = Counter()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 })
        // The snapshot provider is asked once per RESUME(since:0), so its call
        // count is a deterministic "Nth companion caught up" signal.
        try await bridge.start(
            snapshot: { await adopts.bump(); return [] },
            onDecision: { _ in })

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }

        let first = RawLANClient(port: port)
        try await first.connect()
        first.send(try Self.resumeFrame(since: 0))
        await adopts.wait(forAtLeast: 1)

        // Second companion connects → server adopts it, supersedes the first.
        let second = RawLANClient(port: port)
        try await second.connect()
        second.send(try Self.resumeFrame(since: 0))
        await adopts.wait(forAtLeast: 2)
        defer { first.close(); second.close(); Task { await bridge.stop() } }

        // If the first connection's stale receive loop had torn down the
        // adopted connection (the bug), this frame would never arrive.
        let id = Self.sid("S3")
        bridge.replicate(Self.started(id), at: Self.t0)
        var companion = FrameLink(pairing: Self.pairing(.companion))
        #expect(try companion.ingest(try await second.nextAppFrame()) == .applied(Self.started(id)))
    }

    /// The core RESUME-outbox proof: a companion that saw the first events,
    /// dropped, and reconnected gets **exactly** the frame it missed replayed
    /// from the host's outbox — byte-for-byte, original `seq` — not a full
    /// re-sync. "Exact delta, not snapshot" is proven two ways: the replayed
    /// frame carries the original next `seq` (a snapshot would re-seal at a
    /// fresh, higher one), and the snapshot provider here returns nothing — so
    /// a wrong snapshot path would deliver no app frame at all and the read
    /// would time out.
    @Test(.timeLimit(.minutes(1)))
    func reconnectReplaysExactlyTheMissedDeltaFromTheOutbox() async throws {
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 })
        let firstReady = ReadySignal()
        try await bridge.start(
            snapshot: { await firstReady.signal(); return [] },
            onDecision: { _ in })

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }

        // First companion attaches and resumes from scratch (empty snapshot).
        let first = RawLANClient(port: port)
        try await first.connect()
        first.send(try Self.resumeFrame(since: 0))
        await firstReady.wait()

        // Host replicates three live events; the companion (its FrameLink kept
        // across the drop) ingests the first two, then "drops" before the third.
        let s4 = Self.sid("S4")
        let s5 = Self.sid("S5")
        bridge.replicate(Self.started(s4), at: Self.t0)
        bridge.replicate(Self.approvalRequested(s4, "ap-1"), at: Self.t0)
        bridge.replicate(Self.started(s5), at: Self.t0)   // the event that gets "missed"

        var companion = FrameLink(pairing: Self.pairing(.companion))
        #expect(try companion.ingest(try await first.nextAppFrame()) == .applied(Self.started(s4)))
        #expect(try companion.ingest(try await first.nextAppFrame()) == .applied(Self.approvalRequested(s4, "ap-1")))
        let resumeSince = companion.lastInboundSeq!   // seq of the last event it saw
        first.close()

        // Reconnect on a fresh socket; RESUME from the companion's high-water
        // mark must replay ONLY the missed third event.
        let second = RawLANClient(port: port)
        try await second.connect()
        second.send(try Self.resumeFrame(since: resumeSince))
        defer { second.close(); Task { await bridge.stop() } }

        let replayed = try await second.nextAppFrame()
        // Proof #1: original seq preserved (= the immediate next after what the
        // companion last saw), not a re-sealed snapshot seq.
        #expect(try FrameCodec.readHeader(replayed).seq == resumeSince &+ 1)
        // Proof #2: it decodes to precisely the missed event; the mirror converges.
        #expect(try companion.ingest(replayed) == .applied(Self.started(s5)))
    }

    /// Host-restart / wraparound convergence (§5.7 RESET). When a companion's
    /// inbound watermark is AHEAD of a fresh Host's seq space — as after the Mac
    /// app restarts while the phone keeps its FrameLink — a plain snapshot would
    /// be sealed at a seq BELOW that watermark and silently dropped by the
    /// companion's replay guard. The Host must RESET first. Proves: the Host's
    /// first frame is a RESET; the snapshot that follows is re-based below the
    /// stale watermark (so it WOULD be dropped without the reset); and `reset()`
    /// is exactly what makes it land.
    @Test(.timeLimit(.minutes(1)))
    func companionAheadOfAFreshHostIsResetBeforeTheSnapshot() async throws {
        let id = Self.sid("S6")
        let burst: [(event: ControlEvent, at: Date)] = [(Self.started(id), Self.t0)]
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 })
        try await bridge.start(snapshot: { burst }, onDecision: { _ in })

        guard let port = await bridge.boundPort() else {
            Issue.record("LAN listener never bound a port")
            return
        }
        let client = RawLANClient(port: port)
        try await client.connect()
        // Resume from a watermark far beyond anything this fresh Host has sealed —
        // i.e. the phone kept its pre-restart FrameLink state.
        client.send(try Self.resumeFrame(since: 9999))
        defer { client.close(); Task { await bridge.stop() } }

        // 1. The Host's FIRST frame is a RESET.
        #expect(try Self.decodeControl(try await client.nextFrame()) == .reset)

        // 2. The snapshot frame that follows is re-based BELOW the stale watermark.
        let snapshotFrame = try await client.nextAppFrame()
        #expect(try FrameCodec.readHeader(snapshotFrame).seq < 9999)

        // 3. Without the reset, a stale-high companion drops it as a replay...
        var stale = FrameLink(pairing: Self.pairing(.companion), lastInboundSeq: 9999)
        #expect(try stale.ingest(snapshotFrame) == .duplicate)
        // ...and after RESET the same frame lands and the mirror converges.
        var fresh = FrameLink(pairing: Self.pairing(.companion), lastInboundSeq: 9999)
        fresh.reset()
        #expect(try fresh.ingest(snapshotFrame) == .applied(Self.started(id)))
    }
}

// MARK: - Test helpers

private enum LANTestError: Error { case timeout }

/// A monotonically increasing counter with an awaitable threshold — used to
/// observe "the Nth companion has been adopted" deterministically (no sleeps).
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
/// independent companion-socket stand-in (no shared code with `LANSocketClient`,
/// so a framing bug in one can't hide a matching bug in the other). All
/// continuation slots are guarded so each resumes exactly once.
private final class RawLANClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "control-tower.lan-test-client")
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
            // The continuation closure is synchronous, so the lock use here is
            // not in an async context.
            setFrameWaiter(continuation)
            queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
                self?.failFrameWaiter(LANTestError.timeout)
            }
        }
    }

    /// Like `nextFrame`, but transparently skips control frames (event_class
    /// 0x01) the way the real companion's `TransportManager` does — so the
    /// host's resumeAck can't masquerade as a replication frame in assertions.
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

    // MARK: - Internals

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
