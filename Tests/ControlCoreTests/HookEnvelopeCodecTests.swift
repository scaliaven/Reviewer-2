import Foundation
import Testing
@testable import ControlCore

/// Round-trip + literal-JSON parity tests for the envelope codec.
///
/// Asserts the `HookEnvelope` ↔ JSON shape defined in
/// docs/design/protocol.md §5.2 (envelope frame) and §5.2.1 (four
/// concrete examples). For each example envelope we (a) decode the
/// literal JSON from the spec into `HookEnvelope`, and (b) round-trip
/// our constructed equivalent through the codec and assert equality.
@Suite("HookEnvelope codec")
struct HookEnvelopeCodecTests {

    // MARK: - Roundtrip per envelope kind

    @Test
    func greetingRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .greeting,
            id: "01HZX5RZGN0000000000000000",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:00.000Z"),
            host: "alex-mbp",
            payload: .greeting(
                HookGreeting(
                    schemaVersion: 1,
                    server: "control-tower-local",
                    capabilities: ["events", "approval-round-trip", "choice-round-trip"]
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func sessionStartedEventRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7H6P",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:01.110Z"),
            host: "alex-mbp",
            payload: .event(
                .sessionStarted(
                    SessionStartedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        agent: .claudeCode,
                        title: "control-tower (main)",
                        summary: "Claude Code started in ~/Desktop/vibe/control-tower",
                        initialStage: .running,
                        focus: FocusTarget(
                            terminalApp: "Ghostty",
                            tty: "/dev/ttys003",
                            workspace: "control-tower",
                            paneTitle: "main"
                        ),
                        agentPayload: .object([
                            "transcript_path": .string(
                                "~/.claude/projects/.../c3a1e6e2-....jsonl"
                            )
                        ])
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func approvalRequestedEventRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7H6Q",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:02.301Z"),
            host: "alex-mbp",
            payload: .event(
                .approvalRequested(
                    ApprovalRequestPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        approvalID: "01HZX5RZHH3SP9SK20J3XZ7H6R",
                        prompt: ApprovalPrompt(
                            title: "Run shell command",
                            summary: "Claude wants to run `rm -rf build/`.",
                            affectedPath: "build/",
                            primaryLabel: "Allow once",
                            secondaryLabel: "Deny",
                            suggestions: []
                        )
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func deliverHookRequestRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .request,
            id: "01HZX5RZK53SP9SK20J3XZ7H6S",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:02.310Z"),
            host: "alex-mbp",
            payload: .request(
                HookRequest(
                    agent: .claudeCode,
                    agentEvent: "PreToolUse",
                    sessionID: HookEnvelopeCodecTests.session(),
                    expectsReply: true,
                    deadlineMs: 86_400_000,
                    agentPayload: .object([
                        "tool_name": .string("Bash"),
                        "tool_input": .object(["command": .string("ls")])
                    ])
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func directiveReplyRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .reply,
            id: "01HZX5RZKS3SP9SK20J3XZ7H6T",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:34.000Z"),
            host: "alex-mbp",
            replyTo: "01HZX5RZK53SP9SK20J3XZ7H6S",
            payload: .reply(
                HookReply(
                    agent: .claudeCode,
                    agentPayload: .object(["permission": .string("allow_once")])
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    // MARK: - Literal JSON parity with §5.2.1

    @Test
    func decodesGreetingExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "greeting",
          "id": "01HZX5RZGN0000000000000000",
          "ts": "2026-05-31T18:42:00.000Z",
          "host": "alex-mbp",
          "greeting": {
            "schema_version": 1,
            "server": "control-tower-local",
            "capabilities": ["events", "approval-round-trip", "choice-round-trip"]
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        #expect(envelope.kind == .greeting)
        #expect(envelope.id == "01HZX5RZGN0000000000000000")
        #expect(envelope.host == "alex-mbp")
        guard case .greeting(let greeting) = envelope.payload else {
            Issue.record("expected greeting payload"); return
        }
        #expect(greeting.schemaVersion == 1)
        #expect(greeting.server == "control-tower-local")
        #expect(greeting.capabilities == ["events", "approval-round-trip", "choice-round-trip"])
    }

    @Test
    func decodesSessionStartedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7H6P",
          "ts": "2026-05-31T18:42:01.110Z",
          "host": "alex-mbp",
          "event": {
            "kind": "session_started",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "agent": "claude_code",
            "title": "control-tower (main)",
            "summary": "Claude Code started in ~/Desktop/vibe/control-tower",
            "initial_stage": "running",
            "focus": {
              "terminal_app": "Ghostty",
              "tty": "/dev/ttys003",
              "workspace": "control-tower",
              "pane_title": "main"
            },
            "agent_payload": {
              "transcript_path": "~/.claude/projects/.../c3a1e6e2-....jsonl"
            }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.sessionStarted(let payload)) = envelope.payload else {
            Issue.record("expected session_started event"); return
        }
        #expect(payload.agent == .claudeCode)
        #expect(payload.initialStage == .running)
        #expect(payload.focus?.terminalApp == "Ghostty")
        #expect(payload.focus?.paneTitle == "main")
        // The agent_payload survives as a JSON object, not a base64 blob.
        guard case .object(let agentPayload) = payload.agentPayload ?? .null,
              case .string(let transcriptPath) = agentPayload["transcript_path"] ?? .null
        else {
            Issue.record("expected agent_payload as object with transcript_path string")
            return
        }
        #expect(transcriptPath == "~/.claude/projects/.../c3a1e6e2-....jsonl")
    }

    @Test
    func decodesApprovalRequestedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7H6Q",
          "ts": "2026-05-31T18:42:02.301Z",
          "host": "alex-mbp",
          "event": {
            "kind": "approval_requested",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "approval_id": "01HZX5RZHH3SP9SK20J3XZ7H6R",
            "prompt": {
              "title": "Run shell command",
              "summary": "Claude wants to run `rm -rf build/`.",
              "affected_path": "build/",
              "primary_label": "Allow once",
              "secondary_label": "Deny",
              "suggestions": []
            }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.approvalRequested(let payload)) = envelope.payload else {
            Issue.record("expected approval_requested event"); return
        }
        #expect(payload.approvalID == "01HZX5RZHH3SP9SK20J3XZ7H6R")
        #expect(payload.prompt.affectedPath == "build/")
        #expect(payload.prompt.primaryLabel == "Allow once")
    }

    @Test
    func decodesDeliverHookRequestExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "request",
          "id": "01HZX5RZK53SP9SK20J3XZ7H6S",
          "ts": "2026-05-31T18:42:02.310Z",
          "host": "alex-mbp",
          "request": {
            "kind": "deliver_hook",
            "agent": "claude_code",
            "agent_event": "PreToolUse",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "expects_reply": true,
            "deadline_ms": 86400000,
            "agent_payload": {
              "tool_name": "Bash",
              "tool_input": { "command": "ls" }
            }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .request(let request) = envelope.payload else {
            Issue.record("expected request payload"); return
        }
        #expect(request.kind == "deliver_hook")
        #expect(request.expectsReply == true)
        #expect(request.deadlineMs == 86_400_000)
        // agent_payload is opaque JSON; preserves its object shape.
        guard case .object(let dict) = request.agentPayload,
              case .string(let toolName) = dict["tool_name"] ?? .null
        else {
            Issue.record("expected agent_payload.tool_name string"); return
        }
        #expect(toolName == "Bash")
    }

    @Test
    func decodesDirectiveReplyExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "reply",
          "id": "01HZX5RZKS3SP9SK20J3XZ7H6T",
          "reply_to": "01HZX5RZK53SP9SK20J3XZ7H6S",
          "ts": "2026-05-31T18:42:34.000Z",
          "host": "alex-mbp",
          "reply": {
            "kind": "directive",
            "agent": "claude_code",
            "agent_payload": { "permission": "allow_once" }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        #expect(envelope.replyTo == "01HZX5RZK53SP9SK20J3XZ7H6S")
        guard case .reply(let reply) = envelope.payload else {
            Issue.record("expected reply payload"); return
        }
        #expect(reply.kind == "directive")
        guard case .object(let dict) = reply.agentPayload,
              case .string(let perm) = dict["permission"] ?? .null
        else {
            Issue.record("expected agent_payload.permission string"); return
        }
        #expect(perm == "allow_once")
    }

    // MARK: - Roundtrip + literal parity for the remaining event kinds
    //
    // The seven event kinds below are exercised here for the first time.
    // Each asserts the real wire keys taken from the payload struct's
    // `CodingKeys` under Sources/ControlCore/Events/ (snake_case, e.g.
    // `session_id`, `choice_id`, `agent_payload`, and — critically for
    // `session_completed` — `completion_kind`, not `kind`, since the
    // outer envelope discriminator is also called `kind`, §5.2 / §5.3).

    @Test
    func activityProgressedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7A01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:03.000Z"),
            host: "alex-mbp",
            payload: .event(
                .activityProgressed(
                    ActivityPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        summary: "Running tests",
                        stage: .running,
                        focus: FocusTarget(terminalApp: "Ghostty", tty: "/dev/ttys003")
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesActivityProgressedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7A01",
          "ts": "2026-05-31T18:42:03.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "activity_progressed",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "summary": "Running tests",
            "stage": "running",
            "focus": { "terminal_app": "Ghostty", "tty": "/dev/ttys003" }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.activityProgressed(let payload)) = envelope.payload else {
            Issue.record("expected activity_progressed event"); return
        }
        #expect(payload.summary == "Running tests")
        #expect(payload.stage == .running)
        #expect(payload.focus?.terminalApp == "Ghostty")
    }

    @Test
    func choiceRequestedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7B01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:04.250Z"),
            host: "alex-mbp",
            payload: .event(
                .choiceRequested(
                    ChoiceRequestPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        choiceID: "01HZX5RZHH3SP9SK20J3XZ7B02",
                        prompt: ChoicePrompt(
                            title: "Pick a branch base",
                            summary: "Which branch should I cut from?",
                            options: ["main", "develop", "release/1.2"]
                        )
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesChoiceRequestedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7B01",
          "ts": "2026-05-31T18:42:04.250Z",
          "host": "alex-mbp",
          "event": {
            "kind": "choice_requested",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "choice_id": "01HZX5RZHH3SP9SK20J3XZ7B02",
            "prompt": {
              "title": "Pick a branch base",
              "summary": "Which branch should I cut from?",
              "options": ["main", "develop", "release/1.2"]
            }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.choiceRequested(let payload)) = envelope.payload else {
            Issue.record("expected choice_requested event"); return
        }
        #expect(payload.choiceID == "01HZX5RZHH3SP9SK20J3XZ7B02")
        #expect(payload.prompt.options == ["main", "develop", "release/1.2"])
    }

    @Test
    func choiceResolvedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7C01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:09.000Z"),
            host: "alex-mbp",
            payload: .event(
                .choiceResolved(
                    ChoiceResolvedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        choiceID: "01HZX5RZHH3SP9SK20J3XZ7B02",
                        selection: .selected(1),
                        summary: "Cut from develop"
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func choiceResolvedResolvedElsewhereRoundtrip() throws {
        // The `resolved_elsewhere` selection wire form has no `index`.
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7C09",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:09.500Z"),
            host: "alex-mbp",
            payload: .event(
                .choiceResolved(
                    ChoiceResolvedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        choiceID: "01HZX5RZHH3SP9SK20J3XZ7B02",
                        selection: .resolvedElsewhere
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesChoiceResolvedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7C01",
          "ts": "2026-05-31T18:42:09.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "choice_resolved",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "choice_id": "01HZX5RZHH3SP9SK20J3XZ7B02",
            "selection": { "kind": "selected", "index": 1 },
            "summary": "Cut from develop"
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.choiceResolved(let payload)) = envelope.payload else {
            Issue.record("expected choice_resolved event"); return
        }
        #expect(payload.choiceID == "01HZX5RZHH3SP9SK20J3XZ7B02")
        #expect(payload.selection == .selected(1))
        #expect(payload.summary == "Cut from develop")
    }

    @Test
    func approvalResolvedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7D01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:34.000Z"),
            host: "alex-mbp",
            payload: .event(
                .approvalResolved(
                    ApprovalResolvedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        approvalID: "01HZX5RZHH3SP9SK20J3XZ7H6R",
                        outcome: .allowOnce,
                        summary: "Allowed `rm -rf build/`"
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesApprovalResolvedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7D01",
          "ts": "2026-05-31T18:42:34.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "approval_resolved",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "approval_id": "01HZX5RZHH3SP9SK20J3XZ7H6R",
            "outcome": "allow_once",
            "summary": "Allowed `rm -rf build/`"
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.approvalResolved(let payload)) = envelope.payload else {
            Issue.record("expected approval_resolved event"); return
        }
        #expect(payload.approvalID == "01HZX5RZHH3SP9SK20J3XZ7H6R")
        #expect(payload.outcome == .allowOnce)
        #expect(payload.summary == "Allowed `rm -rf build/`")
    }

    @Test
    func sessionCompletedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7E01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:43:00.000Z"),
            host: "alex-mbp",
            payload: .event(
                .sessionCompleted(
                    SessionCompletedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        summary: "Turn complete",
                        kind: .turn,
                        interrupted: false
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func sessionCompletedSerialisesCompletionKindWireKey() throws {
        // The payload's `kind` property is renamed to `completion_kind`
        // on the wire (SessionCompletedPayload.CodingKeys) so it does not
        // collide with the event discriminator `kind`. Assert the encoded
        // bytes carry `completion_kind` and NOT a second `"kind":"turn"`.
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7E02",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:43:01.000Z"),
            host: "alex-mbp",
            payload: .event(
                .sessionCompleted(
                    SessionCompletedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        summary: "Session ended",
                        kind: .session,
                        interrupted: true
                    )
                )
            )
        )
        let encoded = try HookCodec.encode(envelope)
        let string = String(decoding: encoded, as: UTF8.self)
        #expect(string.contains("\"completion_kind\":\"session\""))
        // The only `"kind"` value present is the event discriminator.
        #expect(string.contains("\"kind\":\"session_completed\""))
        #expect(!string.contains("\"kind\":\"session\""))
    }

    @Test
    func decodesSessionCompletedExampleLiteral() throws {
        // Wire key is `completion_kind`, per §5.3 / the payload CodingKeys.
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7E01",
          "ts": "2026-05-31T18:43:00.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "session_completed",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "summary": "Session ended",
            "completion_kind": "session",
            "interrupted": true
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.sessionCompleted(let payload)) = envelope.payload else {
            Issue.record("expected session_completed event"); return
        }
        #expect(payload.summary == "Session ended")
        #expect(payload.kind == .session)
        #expect(payload.interrupted == true)
    }

    @Test
    func focusUpdatedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7F01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:43:05.000Z"),
            host: "alex-mbp",
            payload: .event(
                .focusUpdated(
                    FocusUpdatedPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        focus: FocusTarget(
                            terminalApp: "Ghostty",
                            tty: "/dev/ttys004",
                            workspace: "control-tower",
                            paneTitle: "feat/foundation"
                        )
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesFocusUpdatedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7F01",
          "ts": "2026-05-31T18:43:05.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "focus_updated",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "focus": {
              "terminal_app": "Ghostty",
              "tty": "/dev/ttys004",
              "workspace": "control-tower",
              "pane_title": "feat/foundation"
            }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.focusUpdated(let payload)) = envelope.payload else {
            Issue.record("expected focus_updated event"); return
        }
        #expect(payload.focus.tty == "/dev/ttys004")
        #expect(payload.focus.paneTitle == "feat/foundation")
    }

    @Test
    func agentMetadataMergedRoundtrip() throws {
        let envelope = HookEnvelope(
            kind: .event,
            id: "01HZX5RZHH3SP9SK20J3XZ7G01",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:43:10.000Z"),
            host: "alex-mbp",
            payload: .event(
                .agentMetadataMerged(
                    AgentMetadataPayload(
                        sessionID: HookEnvelopeCodecTests.session(),
                        agent: .claudeCode,
                        agentPayload: .object([
                            "model": .string("claude-opus-4-8"),
                            "tokens": .integer(12_345)
                        ])
                    )
                )
            )
        )
        try assertRoundtrip(envelope)
    }

    @Test
    func decodesAgentMetadataMergedExampleLiteral() throws {
        let json = """
        {
          "v": 1,
          "kind": "event",
          "id": "01HZX5RZHH3SP9SK20J3XZ7G01",
          "ts": "2026-05-31T18:43:10.000Z",
          "host": "alex-mbp",
          "event": {
            "kind": "agent_metadata_merged",
            "session_id": "alex-mbp:claude_code:c3a1e6e2-1234-4567-89ab-cdef01234567",
            "agent": "claude_code",
            "agent_payload": { "model": "claude-opus-4-8", "tokens": 12345 }
          }
        }
        """
        let envelope = try HookCodec.decode(Data(json.utf8))
        guard case .event(.agentMetadataMerged(let payload)) = envelope.payload else {
            Issue.record("expected agent_metadata_merged event"); return
        }
        #expect(payload.agent == .claudeCode)
        guard case .object(let dict) = payload.agentPayload,
              case .string(let model) = dict["model"] ?? .null,
              case .integer(let tokens) = dict["tokens"] ?? .null
        else {
            Issue.record("expected agent_payload object with model + tokens"); return
        }
        #expect(model == "claude-opus-4-8")
        #expect(tokens == 12_345)
    }

    // MARK: - Negative paths

    @Test
    func rejectsUnknownKind() {
        let json = """
        {"v":1,"kind":"banana","id":"x","ts":"2026-01-01T00:00:00.000Z","host":"h"}
        """
        #expect(throws: (any Error).self) {
            try HookCodec.decode(Data(json.utf8))
        }
    }

    @Test
    func rejectsUnknownMajorVersion() {
        let json = """
        {"v":2,"kind":"greeting","id":"x","ts":"2026-01-01T00:00:00.000Z","host":"h",
         "greeting":{"schema_version":1,"server":"x","capabilities":[]}}
        """
        #expect(throws: (any Error).self) {
            try HookCodec.decode(Data(json.utf8))
        }
    }

    @Test
    func encodedFrameEndsWithNewline() throws {
        let envelope = HookEnvelope(
            kind: .greeting,
            id: "01HZX5RZGN0000000000000000",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:00.000Z"),
            host: "alex-mbp",
            payload: .greeting(
                HookGreeting(schemaVersion: 1, server: "control-tower-local", capabilities: [])
            )
        )
        let encoded = try HookCodec.encode(envelope)
        #expect(encoded.last == 0x0A)
        // NDJSON: exactly one trailing newline; no embedded newlines.
        let withoutTrailing = encoded.dropLast()
        #expect(!withoutTrailing.contains(0x0A))
    }

    @Test
    func encodedTimestampUsesMillisecondPrecision() throws {
        let envelope = HookEnvelope(
            kind: .greeting,
            id: "01HZX5RZGN0000000000000000",
            ts: HookEnvelopeCodecTests.iso("2026-05-31T18:42:11.412Z"),
            host: "alex-mbp",
            payload: .greeting(
                HookGreeting(schemaVersion: 1, server: "control-tower-local", capabilities: [])
            )
        )
        let encoded = try HookCodec.encode(envelope)
        let string = String(decoding: encoded, as: UTF8.self)
        #expect(string.contains("\"2026-05-31T18:42:11.412Z\""))
    }

    // MARK: - Helpers

    private func assertRoundtrip(
        _ envelope: HookEnvelope,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let encoded = try HookCodec.encode(envelope)
        #expect(encoded.last == 0x0A, sourceLocation: sourceLocation)
        let decoded = try HookCodec.decode(encoded)
        #expect(decoded == envelope, sourceLocation: sourceLocation)
    }

    static func iso(_ string: String) -> Date {
        // The test fixtures use the spec's millisecond-precision form.
        HookCodec.decodeRFC3339(string) ?? Date(timeIntervalSince1970: 0)
    }

    static func session() -> SessionIdentity {
        SessionIdentity(
            host: "alex-mbp",
            agent: .claudeCode,
            agentLocalID: "c3a1e6e2-1234-4567-89ab-cdef01234567"
        )
    }
}
