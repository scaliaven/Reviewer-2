import Foundation
import Testing
@testable import ControlCore

/// Tests for the Claude-hook → `ControlEvent` adapter (`HookEventMapper`) and
/// the `MacSessionMonitor` that applies its output through the reducer.
@Suite("Hook event mapper + Mac monitor")
struct HookEventMapperTests {

    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func sid(_ local: String) -> SessionIdentity {
        SessionIdentity(host: "alex-mbp", agent: .claudeCode, agentLocalID: local)
    }

    static func request(
        _ event: String,
        payload: JSONValue = .object([:]),
        local: String = "s1"
    ) -> HookRequest {
        HookRequest(
            agent: .claudeCode,
            agentEvent: event,
            sessionID: sid(local),
            expectsReply: HookEventMapper.expectsReply(event),
            deadlineMs: 0,
            agentPayload: payload)
    }

    // MARK: - Mapping

    @Test
    func sessionStartBecomesRunningSession() {
        let event = HookEventMapper.controlEvent(
            for: Self.request("SessionStart", payload: .object(["source": .string("startup")])),
            requestID: "r1", at: Self.t0)
        guard case let .sessionStarted(p)? = event else { Issue.record("not sessionStarted"); return }
        #expect(p.sessionID == Self.sid("s1"))
        #expect(p.initialStage == .running)
    }

    @Test
    func permissionRequestBecomesApprovalBoundToRequestID() {
        let payload: JSONValue = .object([
            "tool_name": .string("Bash"),
            "tool_input": .object(["command": .string("rm -rf build/")]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PermissionRequest", payload: payload),
            requestID: "env-42", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.approvalID == "env-42")                 // bound to the hook delivery id
        #expect(p.prompt.title == "Run Bash")
        #expect(p.prompt.summary == "`rm -rf build/`")
        #expect(p.prompt.affectedPath == nil)
    }

    @Test
    func preToolUseFileEditCarriesAffectedPath() {
        let payload: JSONValue = .object([
            "tool_name": .string("Edit"),
            "tool_input": .object(["file_path": .string("/repo/src/App.swift")]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PreToolUse", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.affectedPath == "/repo/src/App.swift")
        #expect(p.prompt.summary == "Edit /repo/src/App.swift")
    }

    @Test
    func askUserQuestionBecomesChoiceNotApproval() {
        // The AskUserQuestion tool carries a multi-option question — it must
        // surface as a `choice` (no Allow/Deny), not an approval card.
        let payload: JSONValue = .object([
            "tool_name": .string("AskUserQuestion"),
            "tool_input": .object([
                "questions": .array([
                    .object([
                        "header": .string("Deploy target"),
                        "question": .string("Which environment should I deploy to?"),
                        "options": .array([
                            .object(["label": .string("Staging")]),
                            .object(["label": .string("Production")]),
                        ]),
                    ]),
                ]),
            ]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PreToolUse", payload: payload),
            requestID: "q-7", at: Self.t0)
        guard case let .choiceRequested(p)? = event else { Issue.record("not choice"); return }
        #expect(p.choiceID == "q-7")
        #expect(p.prompt.title == "Deploy target")
        #expect(p.prompt.summary == "Which environment should I deploy to?")
        #expect(p.prompt.options == ["Staging", "Production"])
    }

    @Test
    func askUserQuestionWithMissingShapeStillYieldsAUsableChoice() {
        // A shape we haven't seen must not crash the mapping — fall back to a
        // generic question with no options rather than nil/approval.
        let event = HookEventMapper.controlEvent(
            for: Self.request("PreToolUse",
                              payload: .object(["tool_name": .string("AskUserQuestion")])),
            requestID: "q-8", at: Self.t0)
        guard case let .choiceRequested(p)? = event else { Issue.record("not choice"); return }
        #expect(p.prompt.options.isEmpty)
        #expect(!p.prompt.summary.isEmpty)
    }

    @Test
    func postToolUseIsActivity() {
        let event = HookEventMapper.controlEvent(
            for: Self.request("PostToolUse", payload: .object(["tool_name": .string("Bash")])),
            requestID: "r", at: Self.t0)
        guard case let .activityProgressed(p)? = event else { Issue.record("not activity"); return }
        #expect(p.summary == "Bash finished")
        #expect(p.stage == .running)
    }

    @Test
    func stopCompletesTurnAndSessionEndCompletesSession() {
        let stop = HookEventMapper.controlEvent(for: Self.request("Stop"), requestID: "r", at: Self.t0)
        guard case let .sessionCompleted(s)? = stop else { Issue.record("not completed"); return }
        #expect(s.kind == .turn)

        let end = HookEventMapper.controlEvent(for: Self.request("SessionEnd"), requestID: "r", at: Self.t0)
        guard case let .sessionCompleted(e)? = end else { Issue.record("not completed"); return }
        #expect(e.kind == .session)
    }

    @Test
    func unknownEventMapsToNil() {
        #expect(HookEventMapper.controlEvent(for: Self.request("PreCompact"), requestID: "r", at: Self.t0) == nil)
    }

    // MARK: - Session naming (Issue 1)

    @Test
    func sessionTitlePrefersRenamedTitle() {
        // `session_title` wins over both cwd and the raw id — this is the
        // "renamed name" the user expects to see.
        let payload: JSONValue = .object([
            "session_title": .string("Ship the relay"),
            "cwd": .string("/Users/alex/code/control-tower"),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("SessionStart", payload: payload, local: "abc-123"),
            requestID: "r", at: Self.t0)
        guard case let .sessionStarted(p)? = event else { Issue.record("not sessionStarted"); return }
        #expect(p.title == "Ship the relay")
        #expect(p.summary == "started in control-tower")
    }

    @Test
    func sessionTitleFallsBackToProjectFolder() {
        // No title → the cwd basename (project folder), not the raw id.
        let payload: JSONValue = .object(["cwd": .string("/Users/alex/code/control-tower")])
        let event = HookEventMapper.controlEvent(
            for: Self.request("SessionStart", payload: payload, local: "abc-123"),
            requestID: "r", at: Self.t0)
        guard case let .sessionStarted(p)? = event else { Issue.record("not sessionStarted"); return }
        #expect(p.title == "control-tower")
    }

    @Test
    func sessionTitleFallsBackToRawIDWhenUnnamed() {
        // No title and no cwd → the raw agent-local id is an acceptable
        // last resort ("raw id ok if there is no session names").
        let event = HookEventMapper.controlEvent(
            for: Self.request("SessionStart", payload: .object(["source": .string("startup")]), local: "abc-123"),
            requestID: "r", at: Self.t0)
        guard case let .sessionStarted(p)? = event else { Issue.record("not sessionStarted"); return }
        #expect(p.title == "abc-123")
        #expect(p.summary == "started (startup)")
    }

    // MARK: - Expanded "what you're approving" body (Issue 4)

    @Test
    func bashBodyCarriesDescriptionAndCommandLines() {
        let payload: JSONValue = .object([
            "tool_name": .string("Bash"),
            "tool_input": .object([
                "command": .string("git add -A\ngit commit -m wip"),
                "description": .string("Commit work"),
            ]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PermissionRequest", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.body == "# Commit work\ngit add -A\ngit commit -m wip")
    }

    @Test
    func editBodyRendersOldNewDiff() {
        let payload: JSONValue = .object([
            "tool_name": .string("Edit"),
            "tool_input": .object([
                "file_path": .string("/repo/App.swift"),
                "old_string": .string("let x = 1"),
                "new_string": .string("let x = 2"),
            ]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PreToolUse", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.body == "/repo/App.swift\n- let x = 1\n+ let x = 2")
    }

    @Test
    func unknownShapeFallsBackToGenericInputFields() {
        // Every tool must have an expandable body — an unrecognised tool_input
        // renders its scalar fields as `key: value` lines (keys sorted).
        let payload: JSONValue = .object([
            "tool_name": .string("SomeTool"),
            "tool_input": .object(["opaque": .integer(7)]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PermissionRequest", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.body == "opaque: 7")
    }

    @Test
    func readBodyFallsBackToInputFields() {
        // Read's input is just file_path (+ optional range): the generic
        // fallback surfaces exactly what's being read, so it's never blank.
        let payload: JSONValue = .object([
            "tool_name": .string("Read"),
            "tool_input": .object([
                "file_path": .string("/repo/Secrets.swift"),
                "limit": .integer(50),
            ]),
        ])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PermissionRequest", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.body == "file_path: /repo/Secrets.swift\nlimit: 50")
    }

    @Test
    func bodyIsNilWhenThereIsNoToolInput() {
        let payload: JSONValue = .object(["tool_name": .string("SomeTool")])
        let event = HookEventMapper.controlEvent(
            for: Self.request("PermissionRequest", payload: payload), requestID: "r", at: Self.t0)
        guard case let .approvalRequested(p)? = event else { Issue.record("not approval"); return }
        #expect(p.prompt.body == nil)
    }

    @Test
    func onlyPermissionRequestExpectsReply() {
        #expect(HookEventMapper.expectsReply("PermissionRequest"))
        #expect(!HookEventMapper.expectsReply("PreToolUse"))
        #expect(!HookEventMapper.expectsReply("Stop"))
    }

    // MARK: - Monitor ingest + reducer

    @Test
    func monitorIngestAdvancesLedger() {
        var monitor = MacSessionMonitor()
        monitor.ingest(Self.request("SessionStart"), requestID: "r1", at: Self.t0)
        let approvalPayload: JSONValue = .object([
            "tool_name": .string("Bash"),
            "tool_input": .object(["command": .string("git push")]),
        ])
        monitor.ingest(Self.request("PermissionRequest", payload: approvalPayload),
                       requestID: "r2", at: Self.t0.addingTimeInterval(1))

        let record = monitor.ledger.records[Self.sid("s1")]
        #expect(record?.stage == .awaitingApproval)
        #expect(record?.pendingApprovalID == "r2")
        #expect(record?.pendingApproval?.summary == "`git push`")
    }

    // MARK: - Directive replies

    @Test
    func directiveRepliesCarryNormalizedDecisionBodies() {
        let req = Self.request("PermissionRequest")
        let allow = MacSessionMonitor.reply(for: req, directive: .allow)
        #expect(allow.agentPayload == .object(["behavior": .string("allow")]))

        let deny = MacSessionMonitor.reply(for: req, directive: .deny(reason: "nope"))
        #expect(deny.agentPayload == .object(["behavior": .string("deny"), "reason": .string("nope")]))

        let defer0 = MacSessionMonitor.reply(for: req, directive: .deferToAgent)
        #expect(defer0.agentPayload == .object(["directive": .string("defer")]))
    }

    @Test
    func allowAlwaysReplyCarriesSetModeUpdatedPermissions() {
        // "Allow & don't ask again" (Issue 3) → allow + a session-scoped
        // setMode, the only documented no-reprompt mechanism (hooks.md §4.3).
        let req = Self.request("PermissionRequest")
        let reply = MacSessionMonitor.reply(for: req, directive: .allowAlways())
        #expect(reply.agentPayload == .object([
            "behavior": .string("allow"),
            "updatedPermissions": .array([
                .object([
                    "type": .string("setMode"),
                    "mode": .string("acceptEdits"),
                    "destination": .string("session"),
                ])
            ]),
        ]))
    }
}
