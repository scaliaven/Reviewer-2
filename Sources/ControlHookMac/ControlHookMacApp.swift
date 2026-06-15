import Foundation
import ControlCore

/// The Mac hook CLI Claude Code invokes for every hook event. It reads the
/// agent's raw hook JSON from stdin, wraps it in a `request` envelope, and
/// delivers it to the local `ControlMac` Unix socket. For round-trip events
/// (`PermissionRequest`) it blocks for the directive and renders it to stdout
/// in Claude's expected shape; everything else is fire-and-forget.
///
/// Fail-open is absolute (invariant #1 / docs/spec/hooks.md §4): every error
/// path exits 0 with no stdout, so the agent never hangs or sees garbage if
/// the listener is gone, the frame is malformed, or the budget elapses.
@main
struct ControlHookMacApp {
    static func main() {
        do {
            let stdinData = FileHandle.standardInput.readDataToEndOfFile()
            guard !stdinData.isEmpty else { return }

            // The agent's hook JSON, preserved as an opaque nested object.
            let payload = (try? JSONDecoder().decode(JSONValue.self, from: stdinData)) ?? .empty
            let agentEvent = payload["hook_event_name"]?.stringValue ?? "Unknown"
            let host = ProcessInfo.processInfo.hostName

            // Derive the session's agent-local id from the payload (the real
            // Claude session UUID), falling back to the transcript path.
            let localID = payload["session_id"]?.stringValue
                ?? payload["transcript_path"]?.stringValue
                ?? "unknown"
            let sessionID = SessionIdentity(host: host, agent: .claudeCode, agentLocalID: localID)

            let expectsReply = HookEventMapper.expectsReply(agentEvent)
            let request = HookRequest(
                agent: .claudeCode,
                agentEvent: agentEvent,
                sessionID: sessionID,
                expectsReply: expectsReply,
                deadlineMs: expectsReply ? approvalTimeoutMs() : 1000,
                agentPayload: payload)

            let envelope = HookEnvelope(
                kind: .request,
                id: ULID.generate(),
                ts: Date(),
                host: host,
                payload: .request(request))

            #if os(macOS)
            let reply = try HookSocketClient.send(
                envelope,
                to: MacSocketPath.resolve(),
                awaitReplyTimeout: expectsReply ? approvalTimeoutSeconds() : nil)

            if let reply, case let .reply(body) = reply.payload,
               let directive = HookDirective.shape(agentEvent: agentEvent, body: body.agentPayload) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(directive)
                FileHandle.standardOutput.write(data)
            }
            #endif
        } catch {
            // Fail-open: any failure → exit 0 silently.
            return
        }
    }

    /// Round-trip wait budget in seconds (env-overridable; default 24h).
    private static func approvalTimeoutSeconds() -> Double {
        if let raw = ProcessInfo.processInfo.environment["CONTROL_TOWER_APPROVAL_TIMEOUT"],
           let value = Double(raw), value > 0 {
            return value
        }
        return 24 * 60 * 60
    }

    private static func approvalTimeoutMs() -> Int {
        Int(approvalTimeoutSeconds() * 1000)
    }
}
