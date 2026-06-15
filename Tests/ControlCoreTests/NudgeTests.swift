#if os(macOS)
import Foundation
import Testing
import CryptoKit
@testable import ControlCore

/// Tests for the free off-LAN **notify-nudge** wake path
/// (`docs/design/notify-nudge.md`): the per-Pairing `NudgeCoordinator` policy
/// (filter / debounce / throttle / backoff / content-free signal), the
/// `HostLANBridge` wire-in (nudge only when NO leg can deliver, never during
/// RESUME replay, never for resolutions), and the pure `NudgeConfig` helpers.
///
/// All sockets are stubbed: the notifier is an in-memory recorder and the Hub
/// leg is a tiny in-memory `HubFrameTransport`, so nothing here touches the
/// network or the Keychain.

// MARK: - Suite A: NudgeCoordinator policy (no sockets)

@Suite("Notify-nudge coordinator")
struct NudgeCoordinatorTests {

    static let pairingID = "pair-nudge-0001"
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func sid(_ local: String) -> SessionIdentity {
        SessionIdentity(host: "Janes-MacBook.local", agent: .claudeCode, agentLocalID: "/Users/jane/x")
    }
    static func started(_ id: SessionIdentity) -> ControlEvent {
        .sessionStarted(SessionStartedPayload(
            sessionID: id, agent: .claudeCode, title: "t", summary: "", initialStage: .running))
    }
    static func approval(_ id: SessionIdentity) -> ControlEvent {
        .approvalRequested(ApprovalRequestPayload(
            sessionID: id, approvalID: "ap-1",
            prompt: ApprovalPrompt(title: "Run", summary: "rm -rf", affectedPath: "x",
                                   primaryLabel: "Allow", secondaryLabel: "Deny")))
    }
    static func choice(_ id: SessionIdentity) -> ControlEvent {
        .choiceRequested(ChoiceRequestPayload(
            sessionID: id, choiceID: "ch-1",
            prompt: ChoicePrompt(title: "Pick", summary: "?", options: ["a", "b"])))
    }
    static func resolved(_ id: SessionIdentity) -> ControlEvent {
        .approvalResolved(ApprovalResolvedPayload(sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
    }

    /// Only `.approvalRequested` / `.choiceRequested` are user-wakeable; a
    /// session update or a resolution must never buzz.
    @Test func firesOnlyForUserWakeableKinds() async throws {
        let id = Self.sid("S")
        #expect(NudgeCoordinator.isUserWakeable(Self.approval(id)))
        #expect(NudgeCoordinator.isUserWakeable(Self.choice(id)))
        #expect(!NudgeCoordinator.isUserWakeable(Self.started(id)))
        #expect(!NudgeCoordinator.isUserWakeable(Self.resolved(id)))

        let recorder = NudgeRecorder()
        let clock = MutableClock(Self.t0)
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: clock.closure)
        // Non-wakeable kinds: nothing fires.
        await coord.consider(Self.started(id))
        await coord.consider(Self.resolved(id))
        try await Self.settle()
        #expect(await recorder.count() == 0)
        // A wakeable kind fires exactly once.
        await coord.consider(Self.approval(id))
        _ = try await recorder.waitForNext()
        #expect(await recorder.count() == 1)
    }

    /// With no companion ever connected (`disconnectedSince == nil`) a blocked
    /// session buzzes immediately — the "phone was never here" case.
    @Test func firesWhenNeverConnected() async throws {
        let recorder = NudgeRecorder()
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: { Self.t0 })
        await coord.consider(Self.approval(Self.sid("S")))
        let signal = try await recorder.waitForNext()
        #expect(signal.eventClass == ControlEventClass.attentionRequested)   // 0x13
    }

    /// A drop inside the >10 s grace window is debounced (transient blip); once
    /// the grace elapses, the next blocked session buzzes.
    @Test func suppressesWithinDisconnectGraceThenFires() async throws {
        let recorder = NudgeRecorder()
        let clock = MutableClock(Self.t0)
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: clock.closure)
        await coord.noteCompanion(connected: false, at: Self.t0)

        // t0 + 5 s: still inside the 10 s grace → suppressed.
        clock.advance(5)
        await coord.consider(Self.approval(Self.sid("S")))
        try await Self.settle()
        #expect(await recorder.count() == 0)

        // t0 + 11 s: grace elapsed → fires.
        clock.advance(6)
        await coord.consider(Self.approval(Self.sid("S")))
        _ = try await recorder.waitForNext()
        #expect(await recorder.count() == 1)
    }

    /// At most one nudge per 30 s window (measured from the last attempt).
    @Test func rateLimitsToOnePerWindow() async throws {
        let recorder = NudgeRecorder()
        let clock = MutableClock(Self.t0)
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: clock.closure)
        await coord.consider(Self.approval(Self.sid("S")))   // fires (t0)
        _ = try await recorder.waitForNext()

        clock.advance(10)                                    // within 30 s → suppressed
        await coord.consider(Self.approval(Self.sid("S")))
        try await Self.settle()
        #expect(await recorder.count() == 1)

        clock.advance(21)                                    // t0 + 31 s → fires again
        await coord.consider(Self.approval(Self.sid("S")))
        _ = try await recorder.waitForNext()
        #expect(await recorder.count() == 2)
    }

    /// A delivery failure (`nudge -> false`) doubles the throttle window via the
    /// `recordResult` feedback — proving the backoff counter is reachable, not
    /// dead code.
    @Test func backoffExtendsWindowAfterFailure() async throws {
        let recorder = NudgeRecorder()
        await recorder.setResult(false)                      // every POST "fails"
        let clock = MutableClock(Self.t0)
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: clock.closure)
        await coord.consider(Self.approval(Self.sid("S")))   // fires (t0), result=false
        _ = try await recorder.waitForNext()
        try await Self.settle()                              // let recordResult(false) land

        // Base window is 30 s; after one failure it is 60 s. t0 + 45 s is inside
        // the *extended* window, so a non-backoff implementation would (wrongly)
        // fire here.
        clock.advance(45)
        await coord.consider(Self.approval(Self.sid("S")))
        try await Self.settle()
        #expect(await recorder.count() == 1)

        // t0 + 65 s clears the 60 s window → fires.
        clock.advance(20)
        await coord.consider(Self.approval(Self.sid("S")))
        _ = try await recorder.waitForNext()
        #expect(await recorder.count() == 2)
    }

    /// The signal handed to the notifier is content-free: the user-authored label
    /// passes through, but no hostname / `$HOME` path can reach it (the
    /// `SessionIdentity` is not even a field of `NudgeSignal`).
    @Test func signalIsContentFree() async throws {
        let recorder = NudgeRecorder()
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: "work laptop", now: { Self.t0 })
        await coord.consider(Self.approval(Self.sid("S")))   // sid carries host + /Users path
        let signal = try await recorder.waitForNext()

        #expect(signal.pairingID == Self.pairingID)
        #expect(signal.eventClass == ControlEventClass.attentionRequested)
        #expect(signal.label == "work laptop")
        // Belt-and-suspenders: nothing identity-shaped leaked into any field.
        let blob = signal.pairingID + (signal.label ?? "") + signal.body
        #expect(!blob.contains("Janes-MacBook"))
        #expect(!blob.contains("/Users/"))
    }

    static func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }
}

// MARK: - Suite B: HostLANBridge wire-in

@Suite("Notify-nudge bridge wire-in")
struct NudgeBridgeTests {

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
            sessionID: id, agent: .claudeCode, title: "t", summary: "", initialStage: .running))
    }
    static func approval(_ id: SessionIdentity) -> ControlEvent {
        .approvalRequested(ApprovalRequestPayload(
            sessionID: id, approvalID: "ap-1",
            prompt: ApprovalPrompt(title: "Run", summary: "rm -rf", affectedPath: "x",
                                   primaryLabel: "Allow", secondaryLabel: "Deny")))
    }
    static func resolved(_ id: SessionIdentity) -> ControlEvent {
        .approvalResolved(ApprovalResolvedPayload(sessionID: id, approvalID: "ap-1", outcome: .allowOnce))
    }
    static func resumeFrame(since: UInt64) throws -> Data {
        var link = FrameLink(pairing: pairing(.companion))
        return try link.sealControl(.resume(since: since))
    }
    fileprivate static func coordinator(_ recorder: NudgeRecorder) -> NudgeCoordinator {
        NudgeCoordinator(pairingID: pairingID, notifier: recorder, label: nil, now: { t0 })
    }
    static func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    /// No live leg (LAN listener bound but no client, no relay): a blocked
    /// session buzzes the user.
    @Test(.timeLimit(.minutes(1)))
    func nudgesWhenNoLegConnected() async throws {
        let recorder = NudgeRecorder()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            nudgeCoordinator: Self.coordinator(recorder))
        try await bridge.start(onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        bridge.replicate(Self.approval(Self.sid("S1")), at: Self.t0)
        let signal = try await recorder.waitForNext()
        #expect(signal.eventClass == ControlEventClass.attentionRequested)
        #expect(signal.pairingID == Self.pairingID)
    }

    /// A non-wakeable event (a resolution) never nudges, even with no leg.
    @Test(.timeLimit(.minutes(1)))
    func noNudgeForResolutions() async throws {
        let recorder = NudgeRecorder()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            nudgeCoordinator: Self.coordinator(recorder))
        try await bridge.start(onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        bridge.replicate(Self.resolved(Self.sid("S1")), at: Self.t0)
        try await Self.settle()
        #expect(await recorder.count() == 0)
    }

    /// The load-bearing wire-in path end-to-end through the REAL drain: a leg
    /// goes up, then drops; `noteNudgeConnectivity` records the disconnect on the
    /// `.hubGone` signal; an approval inside the >10 s grace is debounced; once
    /// the grace elapses, the next approval buzzes. Drives the bridge's own
    /// `lanConnected || hubConnected` bookkeeping and the both-legs-down
    /// transition — not just the coordinator in isolation. One shared
    /// `MutableClock` feeds both the bridge (disconnect stamp) and the
    /// coordinator (grace check) so the timing is deterministic.
    @Test(.timeLimit(.minutes(1)))
    func legDropThenGraceThenNudgesThroughBridge() async throws {
        let clock = MutableClock(Self.t0)
        let recorder = NudgeRecorder()
        let coord = NudgeCoordinator(pairingID: Self.pairingID, notifier: recorder,
                                     label: nil, now: clock.closure)
        let loopback = NudgeHubLoopback()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: clock.closure,
            hubTransportFactory: { loopback }, nudgeCoordinator: coord)
        let ready = NudgeReady()
        try await bridge.start(snapshot: { await ready.signal(); return [] }, onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        // Bring the Hub leg up (RESUME(0) → snapshot fires ⇒ leg connected).
        await loopback.deliverToHost(try Self.resumeFrame(since: 0))
        await ready.wait()

        // Drop it. `.hubGone` is yielded before `drop()` returns, so the next
        // `replicate` (also a serial-stream yield) is drained strictly after the
        // disconnect is recorded — both legs are now down.
        await loopback.drop()

        // Inside the 10 s grace → debounced, no buzz.
        bridge.replicate(Self.approval(Self.sid("S-grace")), at: Self.t0)
        try await Self.settle()
        #expect(await recorder.count() == 0)

        // Past the grace → buzzes exactly once.
        clock.advance(11)
        bridge.replicate(Self.approval(Self.sid("S-fire")), at: Self.t0)
        let signal = try await recorder.waitForNext()
        #expect(signal.eventClass == ControlEventClass.attentionRequested)
        #expect(await recorder.count() == 1)
    }

    /// With a live leg up, neither a live approval NOR the RESUME snapshot burst
    /// (which carries an approval) nudges — proving the wire-in is gated on
    /// connectivity AND that the snapshot-replay path is structurally off the
    /// `.event` arm (notify-nudge.md §4).
    @Test(.timeLimit(.minutes(1)))
    func noNudgeWhenALegIsConnectedIncludingReplay() async throws {
        let recorder = NudgeRecorder()
        let loopback = NudgeHubLoopback()
        let bridge = HostLANBridge(
            pairing: Self.pairing(.host), advertiseBonjour: false, now: { Self.t0 },
            hubTransportFactory: { loopback },
            nudgeCoordinator: Self.coordinator(recorder))
        let ready = NudgeReady()
        let approvalID = Self.sid("S-snap")
        try await bridge.start(
            // The snapshot itself contains a pending approval; it must NOT nudge.
            snapshot: { await ready.signal(); return [
                (Self.started(approvalID), Self.t0),
                (Self.approval(approvalID), Self.t0),
            ] },
            onDecision: { _ in })
        defer { Task { await bridge.stop() } }

        // Bring the Hub leg fully up and trigger the snapshot replay.
        await loopback.deliverToHost(try Self.resumeFrame(since: 0))
        await ready.wait()

        // A live approval over the (connected) leg also must not nudge.
        bridge.replicate(Self.approval(Self.sid("S-live")), at: Self.t0)
        try await Self.settle()
        #expect(await recorder.count() == 0)
    }
}

// MARK: - Suite C: NudgeConfig pure helpers (no Keychain)

@Suite("Notify-nudge config")
struct NudgeConfigTests {

    @Test func disabledConfigMakesNoNotifier() {
        #expect(NudgeConfig.disabled.makeNotifier() == nil)
    }

    @Test func enabledNtfyNeedsATopic() {
        var cfg = NudgeConfig.disabled
        cfg.enabled = true
        cfg.provider = .ntfy
        #expect(cfg.makeNotifier() == nil)                   // no topic yet
        cfg.ntfyTopic = "ct-abc123"
        #expect(cfg.makeNotifier() != nil)
    }

    @Test func enabledWebhookNeedsAURL() {
        var cfg = NudgeConfig.disabled
        cfg.enabled = true
        cfg.provider = .webhook
        #expect(cfg.makeNotifier() == nil)
        cfg.webhookURL = "https://example.com/hook"
        #expect(cfg.makeNotifier() != nil)
    }

    @Test func randomTopicIsPrefixedSecretAndUnique() {
        let a = NudgeConfig.randomTopic()
        let b = NudgeConfig.randomTopic()
        #expect(a.hasPrefix("ct-"))
        #expect(a.count >= 20)                               // "ct-" + 18 chars
        #expect(a != b)                                      // CSPRNG → distinct
    }
}

// MARK: - Test doubles (file-scoped)

private enum NudgeTestError: Error { case timeout }

/// Records every `NudgeSignal` POSTed and lets a test await the next one. The
/// returned 2xx hint is settable so backoff can be exercised.
private actor NudgeRecorder: NudgeNotifier {
    private var signals: [NudgeSignal] = []
    private var delivered = 0          // cursor so each waitForNext consumes a *new* signal
    private var result = true
    private var waiter: CheckedContinuation<NudgeSignal, Error>?

    func setResult(_ ok: Bool) { result = ok }
    func count() -> Int { signals.count }

    func nudge(_ signal: NudgeSignal) async -> Bool {
        signals.append(signal)
        if let waiter {
            self.waiter = nil
            delivered += 1
            waiter.resume(returning: signal)
        }
        return result
    }

    /// Blocks until a signal *not yet returned by a prior call* arrives, so a
    /// later assertion can't race the detached POST that produces it.
    func waitForNext(timeoutMs: Int = 3000) async throws -> NudgeSignal {
        if delivered < signals.count {
            defer { delivered += 1 }
            return signals[delivered]
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            Task {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                await self.failWaiter()
            }
        }
    }

    private func failWaiter() {
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: NudgeTestError.timeout)
        }
    }
}

/// A movable clock for deterministic throttle/debounce tests.
private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ start: Date) { t = start }
    func advance(_ seconds: TimeInterval) { lock.lock(); t = t.addingTimeInterval(seconds); lock.unlock() }
    var closure: @Sendable () -> Date { { [self] in self.lock.lock(); defer { self.lock.unlock() }; return self.t } }
}

/// Minimal in-memory Hub transport: enough to bring the bridge's Hub leg up and
/// inject a companion→host RESUME. Host→companion sends are discarded (the nudge
/// tests only care about leg connectivity, not the replicated bytes).
private actor NudgeHubLoopback: HubFrameTransport {
    private var onFrame: (@Sendable (Data) async -> Void)?
    private var onClose: (@Sendable (String) async -> Void)?
    private var dropped = false              // once dropped, reconnects fail → leg stays down

    func connect(
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) async throws {
        if dropped { throw NudgeTestError.timeout }   // simulate the relay still being unreachable
        self.onFrame = onFrame
        self.onClose = onClose
    }
    func send(frame: Data) async throws {}
    func disconnect() { onFrame = nil }
    func deliverToHost(_ frame: Data) async { await onFrame?(frame) }

    /// Fire the bridge's `onClose` so it sees the Hub leg go down (and, because
    /// `dropped` is now set, its auto-reconnect can't quietly bring it back up).
    func drop() async {
        dropped = true
        let close = onClose
        onFrame = nil
        onClose = nil
        await close?("dropped")
    }
}

/// One-shot readiness latch (the snapshot-fired signal).
private actor NudgeReady {
    private var ready = false
    private var waiter: CheckedContinuation<Void, Never>?
    func signal() { ready = true; if let waiter { self.waiter = nil; waiter.resume() } }
    func wait() async { if ready { return }; await withCheckedContinuation { waiter = $0 } }
}
#endif
