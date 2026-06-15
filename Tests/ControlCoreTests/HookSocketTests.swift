#if os(macOS)
import Foundation
import Testing
@testable import ControlCore

/// Tests the Mac's local Unix-socket loopback end to end: a real
/// `HookSocketListener` bound on a temp path, a real `HookSocketClient`
/// connecting over it, exchanging actual NDJSON envelopes. The Swift sibling
/// of the Python `test_daemon` loopback.
@Suite("Hook socket listener + client")
struct HookSocketTests {

    static func tempSocketPath(_ tag: String) -> String {
        // /tmp keeps the path well under sun_path's 104-byte limit.
        "/tmp/ct-hooktest-\(tag)-\(ProcessInfo.processInfo.processIdentifier)-\(UInt32.random(in: 0..<UInt32.max)).sock"
    }

    static func request(id: String, event: String, expectsReply: Bool) -> HookEnvelope {
        HookEnvelope(
            kind: .request, id: id, ts: Date(),
            payload: .request(HookRequest(
                agent: .claudeCode, agentEvent: event,
                sessionID: SessionIdentity(host: "m", agent: .claudeCode, agentLocalID: "s"),
                expectsReply: expectsReply, deadlineMs: 1000, agentPayload: .object([:]))))
    }

    /// Starts a listener on a background thread; returns it once bound.
    static func startListener(
        path: String,
        handle: @escaping @Sendable (HookEnvelope) -> HookEnvelope?
    ) -> HookSocketListener {
        let listener = HookSocketListener(socketPath: path)
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? listener.serve(onReady: { ready.signal() }, handle: handle)
        }
        _ = ready.wait(timeout: .now() + 5)
        return listener
    }

    @Test
    func roundTripDeliversGreetingThenCorrelatedReply() throws {
        let path = Self.tempSocketPath("rt")
        let listener = Self.startListener(path: path) { envelope in
            guard case let .request(req) = envelope.payload else { return nil }
            let reply = HookReply(agent: req.agent, agentPayload: .object(["behavior": .string("allow")]))
            return HookEnvelope(
                kind: .reply, id: ULID.generate(), ts: Date(),
                replyTo: envelope.id, payload: .reply(reply))
        }
        defer { listener.stop() }

        let reply = try HookSocketClient.send(
            Self.request(id: "req-1", event: "PermissionRequest", expectsReply: true),
            to: path, awaitReplyTimeout: 2.0)

        #expect(reply != nil)
        #expect(reply?.replyTo == "req-1")
        guard case let .reply(body)? = reply?.payload else { Issue.record("not a reply"); return }
        #expect(body.agentPayload == .object(["behavior": .string("allow")]))
    }

    @Test
    func fireAndForgetReturnsNilAndStillDelivers() throws {
        let path = Self.tempSocketPath("faf")
        let received = DispatchSemaphore(value: 0)
        let listener = Self.startListener(path: path) { _ in
            received.signal()
            return nil  // fire-and-forget: no reply
        }
        defer { listener.stop() }

        let result = try HookSocketClient.send(
            Self.request(id: "req-2", event: "Stop", expectsReply: false),
            to: path, awaitReplyTimeout: nil)
        #expect(result == nil)
        #expect(received.wait(timeout: .now() + 2) == .success)  // the listener got it
    }

    @Test
    func connectToAbsentListenerThrows() {
        let path = Self.tempSocketPath("absent")  // never bound
        #expect(throws: (any Error).self) {
            try HookSocketClient.send(
                Self.request(id: "x", event: "Stop", expectsReply: false), to: path)
        }
    }

    @Test
    func monitorWiredThroughTheSocketAdvancesItsLedger() throws {
        // The realistic wiring: the listener's handler ingests into a
        // MacSessionMonitor (serialised behind a lock) and replies with the
        // fail-open directive.
        let path = Self.tempSocketPath("mon")
        let box = MonitorBox()
        let listener = Self.startListener(path: path) { envelope in
            guard case let .request(req) = envelope.payload else { return nil }
            box.ingest(req, requestID: envelope.id, at: envelope.ts)
            guard req.expectsReply else { return nil }
            let reply = MacSessionMonitor.reply(for: req, directive: .deferToAgent)
            return HookEnvelope(
                kind: .reply, id: ULID.generate(), ts: Date(),
                replyTo: envelope.id, payload: .reply(reply))
        }
        defer { listener.stop() }

        let start = HookEnvelope(
            kind: .request, id: "s1", ts: Date(),
            payload: .request(HookRequest(
                agent: .claudeCode, agentEvent: "SessionStart",
                sessionID: SessionIdentity(host: "m", agent: .claudeCode, agentLocalID: "abc"),
                expectsReply: false, deadlineMs: 0, agentPayload: .object([:]))))
        _ = try HookSocketClient.send(start, to: path, awaitReplyTimeout: nil)

        // Give the fire-and-forget connection a beat to run the handler.
        #expect(box.waitForCount(1, timeout: 2))
        #expect(box.ledger().records[SessionIdentity(host: "m", agent: .claudeCode, agentLocalID: "abc")]?.stage == .running)
    }

    /// A tiny lock-guarded box so the connection thread and the test thread
    /// share the monitor safely.
    final class MonitorBox: @unchecked Sendable {
        private var monitor = MacSessionMonitor()
        private var count = 0
        private let lock = NSCondition()
        func ingest(_ req: HookRequest, requestID: String, at ts: Date) {
            lock.lock(); monitor.ingest(req, requestID: requestID, at: ts); count += 1
            lock.signal(); lock.unlock()
        }
        func ledger() -> SessionLedger { lock.lock(); defer { lock.unlock() }; return monitor.ledger }
        func waitForCount(_ n: Int, timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            lock.lock(); defer { lock.unlock() }
            while count < n {
                if !lock.wait(until: deadline) { return count >= n }
            }
            return true
        }
    }
}
#endif
