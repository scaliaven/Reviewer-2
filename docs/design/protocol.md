# Reviewer 2 — Wire Protocol & Session State Machine

*Design memo. Clean-room rewrite informed by reading open-vibe-island (OSS).
No code, type names, or distinctive identifiers from the prior art are
re-used. Citations point to the prior-art repo for traceability only.*

---

## 1. Scope

This memo specifies (a) the framing and event vocabulary that flows from
agent hooks into the Reviewer 2 app, and (b) the state machine that a
single agent session traverses inside the app. It does **not** cover the
encrypted multi-Mac relay, persistence, or UI bindings — those are
sibling memos.

---

## 2. What open-vibe-island does (factual summary)

The reference implementation lives under
`open-vibe-island/Sources/OpenIslandCore/`. The relevant surface area:

### 2.1 Transport & framing

- **Channel.** A single per-user Unix domain socket under
  `~/Library/Application Support/<vendor>/bridge.sock`, with a fallback
  legacy path under `/tmp`. The path is overridable through an
  environment variable. See
  `open-vibe-island/Sources/OpenIslandCore/BridgeTransport.swift` lines
  4–37.
- **Framing.** Newline-delimited JSON. Each frame is a single JSON
  object terminated by `\n`. There is no length prefix, no chunking,
  no compression. Parsing is "scan buffer for `\n`, decode the slice".
  See `BridgeTransport.swift` lines 309–345.
- **Top-level envelope.** A four-way tagged union — `hello`, `event`,
  `command`, `response` — encoded as `{ "type": "...", "<type>": {...} }`.
  See `BridgeTransport.swift` lines ~252–307.
- **Handshake.** Server sends a `hello` frame as soon as a client
  connects, carrying a protocol version (integer 1) and a server label
  string (`BridgeTransport.swift` lines 68–76;
  `BridgeServer.swift` line ~253).
- **Roles.** A client may register itself with a role. In the current
  enum the only role is "observer" (`BridgeTransport.swift` lines
  78–80). Hook CLIs are unregistered — they just open a connection,
  send one or more `command` frames, optionally read responses, and
  close.

### 2.2 Top-level envelope variants

The envelope's `type` field is one of:

| Variant   | Direction        | Carries                                                       |
| --------- | ---------------- | ------------------------------------------------------------- |
| hello     | server → client  | protocol version + server label                               |
| event     | server → client  | an `AgentEvent` (state-change broadcast)                      |
| command   | client → server  | a `BridgeCommand` (RPC-ish request, may want a response)      |
| response  | server → client  | a `BridgeResponse` (ack, or a per-agent directive)            |

`BridgeCommand` is itself a tagged union, with variants for "register
client", "request a question prompt for a session", "resolve a pending
permission", "answer a pending question", and one
`process<Vendor>Hook` variant per supported agent. `BridgeResponse`
covers `acknowledged` plus one `<vendor>HookDirective` per agent that
needs a turn-around reply (Codex, Claude Code, OpenCode, Cursor).
See `BridgeTransport.swift` lines 82–250.

### 2.3 Event vocabulary

The state-change vocabulary lives in
`open-vibe-island/Sources/OpenIslandCore/AgentEvent.swift`. Twelve
variants, all carrying a session ID and a timestamp:

1. `sessionStarted` — a new agent session is observed.
2. `activityUpdated` — a session's free-text summary and `phase`
   changes (used for prompt-submitted, tool-running, tool-finished,
   notification, subagent start/stop, pre-compact, etc. — essentially
   the "something happened, here's a one-line summary" channel).
3. `permissionRequested` — agent wants user approval before running a
   tool; carries title, summary, affected path, button labels, optional
   suggested rule updates.
4. `questionAsked` — agent posed a multi-choice question; carries the
   prompt struct.
5. `sessionCompleted` — turn or whole session has ended; carries an
   `isInterrupt` flag and an `isSessionEnd` flag distinguishing a
   turn boundary from full teardown.
6. `jumpTargetUpdated` — terminal/IDE focus hints (app, workspace,
   pane, TTY, tmux target, etc.) changed.
7. `sessionMetadataUpdated` — Codex-specific metadata refresh.
8. `claudeSessionMetadataUpdated` — Claude-specific metadata refresh.
9. `geminiSessionMetadataUpdated` — Gemini-specific metadata refresh.
10. `openCodeSessionMetadataUpdated` — OpenCode-specific metadata refresh.
11. `cursorSessionMetadataUpdated` — Cursor-specific metadata refresh.
12. `actionableStateResolved` — pending approval/question was handled
    outside the app (e.g., user answered in the terminal); clears the
    pending UI state without forcing completion.

The five per-vendor metadata events all have the same shape modulo the
typed payload — they exist because per-agent metadata structs differ.

### 2.4 Session phase machine

`SessionPhase` in
`open-vibe-island/Sources/OpenIslandCore/AgentSession.swift` (lines
~109–136) has four values:

```
running, waitingForApproval, waitingForAnswer, completed
```

`requiresAttention` is true for the two `waiting*` phases. There is no
explicit "starting" or "errored" phase; both fold into `running` or
`completed`. The reducer in
`open-vibe-island/Sources/OpenIslandCore/SessionState.swift` is a
pure(-ish) value-type method, `mutating func apply(_ event: AgentEvent)`,
that mutates an in-memory dictionary keyed by session ID.

Key transition rules (from `SessionState.swift` lines 56–225):

- `sessionStarted` upserts the session, preserving `firstSeenAt` if the
  session existed before. It resets liveness counters.
- `activityUpdated` advances phase to whatever the payload requests,
  **unless** the session is currently awaiting approval or an answer
  and the new phase is `running` — in that case the actionable state is
  preserved (so a stray tool-end event does not silently dismiss an
  approval card).
- `permissionRequested` forces phase to `waitingForApproval` and clears
  any pending question.
- `questionAsked` forces phase to `waitingForAnswer` and clears any
  pending permission.
- `sessionCompleted` forces phase to `completed` and clears pending
  interactions, for **both** `completion_kind`s. The `isSessionEnd`
  distinction no longer changes the reducer's disposition — a kept
  `completed` row is removed later by the app-layer reflective-grace
  reaper regardless of which kind produced it (§5.4 ‡), since
  `SessionEnd` is unreliable and a stale turn-completed row needs the
  same cleanup.
- `actionableStateResolved` walks phase back to `running` only if the
  current phase is one of the waiting phases — otherwise it is a no-op.
- The metadata events touch only metadata fields and `updatedAt`.

There are also two non-event mutators: `resolvePermission(sessionID:
resolution:)` and `answerQuestion(sessionID: response:)`, which the
bridge server calls when the *user* answers in the app UI. These mirror
the corresponding event transitions but carry user-visible summary text
that varies per agent.

Process-liveness reconciliation (`markProcessLiveness`,
`dismissSession`, `removeInvisibleSessions`) lives in the same reducer
struct but is driven by polling, not by the wire — it bumps a
`processNotSeenCount` and marks a session ended after two consecutive
misses. See `SessionState.swift` lines 345–449. The
`docs/session-state-refactor.md` memo (lines 60–110) makes the
philosophy explicit: process discovery is the authoritative source for
existence; hooks enrich.

### 2.5 Source of truth

There is one reducer (`SessionState.apply`), called from one owner
(`AppModel` in the app target, per
`open-vibe-island/CLAUDE.md` "Key files"). The bridge server keeps a
local working `SessionState` that the app overwrites with snapshots
whenever its own copy advances (`BridgeServer.swift` lines 76–82,
173–178) — this is a one-way replication so the server can answer
queries like "does this session ID exist?" without owning state.

### 2.6 Per-agent payload shapes

Each agent gets its own payload struct, hand-written to match that
agent's hook contract:

- `ClaudeHooks.swift` defines an enum of hook event names
  (`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
  `PostToolUseFailure`, `PermissionRequest`, `PermissionDenied`,
  `Notification`, `Stop`, `StopFailure`, `SubagentStart`,
  `SubagentStop`, `PreCompact`, `SessionEnd`) plus permission-update
  destinations, behaviors, rule values, and a recursive
  `ClaudeHookJSONValue` for arbitrary tool inputs. Sub-agent IDs flow
  through the payload — parent sessions absorb subagent lifecycle as
  metadata rather than as separate sessions.
- `CodexHooks.swift` — five event names (`SessionStart`, `PreToolUse`,
  `PostToolUse`, `UserPromptSubmit`, `Stop`), permission modes, a
  `command` string for shell tool inputs, plus terminal-context fields
  (`terminal_app`, `terminal_session_id`, `terminal_tty`,
  `warp_pane_uuid`, …) that the hook CLI back-fills from its env.
- `CursorHooks.swift` — six event names (`beforeSubmitPrompt`,
  `beforeShellExecution`, `beforeMCPExecution`, `beforeReadFile`,
  `afterFileEdit`, `stop`); identifies the session by
  `conversation_id` + `generation_id`, not a single UUID.
- `GeminiHooks.swift` and `KimiHookInstaller.swift` follow the same
  pattern at smaller scale.

The bridge envelope therefore is **not** agent-agnostic at the wire
level — each agent has its own command variant carrying its own typed
payload, and each agent has its own metadata-update event variant. The
*reducer* state model is agent-agnostic except for typed metadata side
slots (one optional struct per agent on `AgentSession`).

### 2.7 Session identity

No single scheme. Each agent uses whatever stable ID its hook contract
gives: Claude Code & forks use the JSONL transcript UUID; Codex uses
its session UUID (with a filter to drop Codex.app's internal
title-generation hooks lacking a transcript, `BridgeServer.swift`
451–456); Cursor uses `conversation_id` (distinct from
`generation_id`); Gemini and OpenCode use their own session IDs. The
app treats every ID as an opaque string and re-derives it from JSONL
filenames when discovery races hooks (`session-state-refactor.md`
§ 3).

### 2.8 Hook → app framing

`OpenIslandHooks/OpenIslandHooksCLI.swift` shows that hooks are
**connection-per-invocation, not per-session**. Each hook fires a fresh
CLI process; the CLI reads stdin, opens the Unix socket, sends one
command frame, optionally waits up to a per-event timeout for a
response (24 hours for blocking permission requests, 45 seconds
otherwise), prints any directive to stdout for the agent to consume,
and exits. If the bridge is unavailable, the CLI exits silently — the
agent keeps running. This is the "fail-open" principle stated in
`docs/architecture.md` line 47 and `CLAUDE.md`.

The app's *observer* clients (e.g., UI processes that just want to
watch state) connect once, read the `hello`, subscribe, and stay
connected for the lifetime of the process (`LocalBridgeClient.swift`).

---

## 3. Strengths worth borrowing

1. **NDJSON over a Unix socket.** Trivial to debug (`nc -U` and
   `jq`), trivial to mock in tests, no framing bugs, no schema
   compiler. Wins on every axis given the message volume is low and
   the producer and consumer are on the same machine for the hook
   case.
2. **Tagged-union envelope with an outer `type` discriminator.**
   Self-describing, future-proof, switchable in one line of parser
   code. We copy the *shape* without copying field names.
3. **A four-value phase enum** (running, waiting-for-approval,
   waiting-for-answer, completed). Enough to drive every UI
   affordance the prior art ships. We adopt the same cardinality.
4. **A single pure reducer (`apply(event)`) as source of truth.**
   Everything from hook input to UI binding flows through one
   method. Testability is excellent and races evaporate.
5. **Actionable-state preservation in the activity-update rule.**
   A mid-stream "tool finished" must not silently dismiss an
   approval card the user is still looking at. Prior art encodes
   this in the reducer; we borrow the rule verbatim.
6. **A dedicated "resolved-elsewhere" event** for when the user
   answered in the terminal instead of in the app. Cleaner than
   overloading the activity-update event.
7. **Asymmetric hook framing.** Permission-request hooks hold the
   socket open and block the agent; everything else acks instantly.
   This asymmetry is correct.
8. **Fail-open hook process.** If the app is dead the hook silently
   no-ops and the agent runs unaffected. The single most important
   reliability property of a tool that hooks third-party CLIs.
9. **Turn-end vs. session-end distinguished by a side-flag** on the
   completion event, not by adding a phase. We adopt under a
   different field name.

---

## 4. Weaknesses or scope mismatches

Reviewer 2's brief is **multi-Mac** with an **encrypted relay** and
a **remote bridge**, which changes a handful of assumptions:

1. **Per-agent command variants leak agent identity into the
   transport.** Every new agent forces a new variant in the command
   union and a matching variant in the response union — combinatorial
   versioning. For a relay that may proxy a long tail of agents we
   want the envelope agent-agnostic, with per-agent shape in an
   opaque sub-field.
2. **Per-agent metadata events.** Same problem in the event channel:
   five near-identical "vendor metadata updated" events.
3. **No envelope-level correlation ID.** Permission round-trips
   currently work because the socket is point-to-point and a
   client-ID table is kept server-side. Over a relay that fans out
   to multiple subscribers we need an explicit `request_id`.
4. **No envelope-level timestamp or sequence number.** Per-event
   timestamps live inside the payload. For a relay that orders,
   deduplicates, and replays, lifting `ts` to the envelope is right.
5. **Heterogeneous session-identity schemes.** Across a multi-Mac
   relay we need (a) host scoping so two Macs' Claude sessions don't
   collide on JSONL UUIDs, and (b) a fallback so the hook can mint
   its own ID. Cursor's two-part `conversation_id`+`generation_id`
   identity is a hint: that belongs in the agent adapter, not the
   reducer.
6. **Unix-socket transport assumes single-user, single-host.** Fine
   for the local bridge. The relay needs a TLS/WebSocket/QUIC
   transport with an authenticated handshake. Envelope grammar can
   be shared; transport below it cannot.
7. **No room for streamed payloads.** NDJSON forbids embedded
   newlines. Decide once how large a single event may be and
   document it.
8. **`SessionEnd` is unreliable** (`docs/session-state-refactor.md`
   makes the case explicitly). Prior art falls back to `ps` polling;
   the relay cannot poll a remote Mac. We need SSH-tunnel liveness
   plus a heartbeat plus a manual dismiss.
9. **Two copies of session state** — `BridgeServer` keeps a working
   `SessionState` *and* the app pushes a snapshot. One-way
   replication. Avoidable by routing everything through the one
   owner.

---

## 5. Our design for Reviewer 2's protocol

### 5.1 Naming map (clean-room)

To prevent collisions with the prior art and to keep grep clean, we
use a different naming family throughout:

| Their term            | Ours                  |
| --------------------- | --------------------- |
| `BridgeEnvelope`      | `HookEnvelope`        |
| `BridgeCommand`       | `HookRequest`         |
| `BridgeResponse`      | `HookReply`           |
| `BridgeHello`         | `HookGreeting`        |
| `AgentEvent`          | `ControlEvent`        |
| `SessionState`        | `SessionLedger`       |
| `AgentSession`        | `SessionRecord`       |
| `SessionPhase`        | `SessionStage`        |
| `apply(_:)` reducer   | `apply(_:)` on ledger |
| `JumpTarget`          | `FocusTarget`         |
| `PermissionRequest`   | `ApprovalPrompt`      |
| `QuestionPrompt`      | `ChoicePrompt`        |
| Agent enum `AgentTool`| `AgentKind`           |

(The reducer method name `apply` is generic enough that re-using it
is not a clean-room concern; the *type it lives on* differs.)

### 5.2 Envelope JSON shape

The envelope is a JSON object terminated by `\n` on the wire. Five
required top-level fields, plus one variant payload:

```json
{
  "v": 1,
  "kind": "event",
  "id": "01HZX5RZGN3SP9SK20J3XZ7H6N",
  "ts": "2026-05-31T18:42:11.412Z",
  "host": "alex-mbp",
  "event": { ... }
}
```

Fields:

- `v` (int, required). Schema major version. Bump on breaking
  changes only. The relay refuses unknown majors.
- `kind` (string, required). Discriminator: `"greeting"`, `"event"`,
  `"request"`, `"reply"`.
- `id` (ULID string, required). Per-envelope unique ID. For
  `"reply"` envelopes, also carry `reply_to` with the originating
  request's `id`.
- `ts` (RFC 3339 string, required). Producer's wall clock at emit
  time. Used for ordering and debugging; *not* used as causal
  authority.
- `host` (string, optional but recommended for relay traffic). Stable
  per-Mac identifier. Set by the hook CLI on emit; the relay refuses
  to forward envelopes whose `host` does not match the authenticated
  identity.
- One of `greeting | event | request | reply`, depending on `kind`,
  carrying the typed payload object.

Why this is different from the prior art: the prior art puts the
typed payload under a key *named the same as the variant*
(`{"type":"event","event":{...}}`). We deliberately keep that ergonomic
sugar — it makes the wire trivially switchable in a parser — but the
field names (`kind` instead of `type`, `event/request/reply` under
the same labels) and the required `v/id/ts/host` envelope frame are
ours.

#### 5.2.1 Concrete examples

**Greeting** (server → client, immediately after accept):

```json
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
```

**Event — session started:**

```json
{
  "v": 1,
  "kind": "event",
  "id": "01HZX5RZHH3SP9SK20J3XZ7H6P",
  "ts": "2026-05-31T18:42:01.110Z",
  "host": "alex-mbp",
  "event": {
    "kind": "session_started",
    "session_id": "alex-mbp:claude:c3a1e6e2-...",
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
```

**Event — approval requested:**

```json
{
  "v": 1,
  "kind": "event",
  "id": "01HZX5RZHH3SP9SK20J3XZ7H6Q",
  "ts": "2026-05-31T18:42:02.301Z",
  "host": "alex-mbp",
  "event": {
    "kind": "approval_requested",
    "session_id": "alex-mbp:claude:c3a1e6e2-...",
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
```

**Request — hook submitting a payload:**

```json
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
    "session_id": "alex-mbp:claude:c3a1e6e2-...",
    "expects_reply": true,
    "deadline_ms": 86400000,
    "agent_payload": { /* raw agent-shaped JSON object, opaque to the relay */ }
  }
}
```

**Reply — directive back to the hook CLI:**

```json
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
```

The `agent_payload` blob is intentionally opaque to the wire layer:
the relay and the reducer do not inspect it. Only the per-agent
adapter on each side knows the typed shape. This is the key
departure from the prior art (§ 4.1, § 4.2): we route agent-specific
quirks through one transparent envelope rather than through a
combinatorial union.

### 5.3 Event vocabulary (control plane)

The relay-visible event kinds (all carried inside an `event` envelope,
discriminated by `event.kind`):

| Kind                    | Trigger                                                  | Required payload fields                                         | Reply expected |
| ----------------------- | -------------------------------------------------------- | --------------------------------------------------------------- | -------------- |
| `session_started`       | First hook for a previously unknown session              | `session_id, agent, title, summary, initial_stage, focus?`      | no             |
| `activity_progressed`   | Generic mid-session progress (prompt, tool, notify, etc.)| `session_id, summary, stage, focus?`                            | no             |
| `approval_requested`    | Agent wants user approval                                | `session_id, approval_id, prompt`                               | yes (out-of-band, via `approval_resolved`) |
| `choice_requested`      | Agent posed a multi-choice question                      | `session_id, choice_id, prompt`                                 | yes (out-of-band, via `choice_resolved`) |
| `approval_resolved`     | User answered (in app, or "handled elsewhere")           | `session_id, approval_id, outcome, summary?`                    | no             |
| `choice_resolved`       | User answered                                            | `session_id, choice_id, selection, summary?`                    | no             |
| `session_completed`     | Turn ended **or** whole session ended                    | `session_id, summary, kind: "turn"|"session", interrupted?`     | no             |
| `focus_updated`         | Terminal/IDE focus hint changed                          | `session_id, focus`                                             | no             |
| `agent_metadata_merged` | Per-agent typed metadata refreshed                       | `session_id, agent, agent_payload`                              | no             |

This shrinks the prior art's 12 variants to 9 by:

- folding the five per-vendor `*SessionMetadataUpdated` events into
  one `agent_metadata_merged` with an `agent` discriminator and an
  opaque `agent_payload`;
- collapsing the two waiting events (`permissionRequested`,
  `questionAsked`) and their handled-elsewhere counterpart
  (`actionableStateResolved`) into two symmetric request/resolve
  pairs (`approval_*`, `choice_*`).

The two `*_resolved` events carry an `outcome` enum
(`allow_once | allow_always | deny | resolved_elsewhere`) and
`selection` enum respectively — sufficient for the reducer to walk
the session back to `running` or `completed` and to clear the
pending prompt.

The trigger column above is descriptive — what the *adapter* fires
in response to which upstream hook is a per-agent concern, parked in
each adapter doc.

### 5.4 Session-stage algebra

`SessionStage`:

```
running, awaiting_approval, awaiting_choice, completed
```

Four values, mirroring the prior art's choice. There is intentionally
no `starting` or `errored` stage; `completed` plus the
`session_completed` event's `interrupted` boolean covers errored
finishes.

Transitions (a "—" cell means no-op / event ignored for this stage):

| From \ Event           | `session_started`              | `activity_progressed` | `approval_requested` | `choice_requested`  | `approval_resolved`   | `choice_resolved`     | `session_completed` ‡       | `focus_updated`            | `agent_metadata_merged`     |
| ---------------------- | ------------------------------ | --------------------- | -------------------- | ------------------- | --------------------- | --------------------- | --------------------------- | -------------------------- | --------------------------- |
| *no record yet*        | → `initial_stage`              | (ignored)             | (ignored)            | (ignored)           | (ignored)             | (ignored)             | (ignored)                   | (ignored)                  | (ignored)                   |
| `running`              | upsert, preserve `first_seen`  | → payload.stage       | → `awaiting_approval`| → `awaiting_choice` | —                     | —                     | → `completed` (both kinds) | merge focus, stage unchanged| merge metadata, stage unchanged|
| `awaiting_approval`    | (warn, treat as new session)   | **preserve** stage if payload.stage == `running`; otherwise → payload.stage | refresh prompt        | → `awaiting_choice` (clears approval) | → `running` or `completed` per outcome | (ignored)             | → `completed` (both kinds) | merge focus                | merge metadata              |
| `awaiting_choice`      | (warn, treat as new session)   | **preserve** stage if payload.stage == `running`; otherwise → payload.stage | → `awaiting_approval` (clears choice) | refresh prompt    | (ignored)             | → `running` or `completed` per selection | → `completed` (both kinds) | merge focus                | merge metadata              |
| `completed`            | re-open: upsert as `running`/payload | → payload.stage  | → `awaiting_approval`| → `awaiting_choice` | —                     | —                     | refresh summary (both kinds) | merge focus                | merge metadata              |

The two "preserve stage if `running`" cells encode the actionable-
state-preservation rule we borrowed (§ 3, item 5): a mid-stream
"tool finished" should not silently dismiss an approval card the
user is still looking at.

‡ **Both `completion_kind`s keep a `completed` row; cleanup is an
app-layer reaper, not the reducer.** A turn boundary (`kind: turn`,
sourced from the `Stop`/`SubagentStop` hooks) drives the row to
`completed` and keeps it, so the next prompt can resume it (`completed`
→ re-open). A whole-session end (`kind: session`, sourced from the
`SessionEnd` hook) is **also** driven to `completed` and kept — so the
user sees a uniform "reflective" view of the finished session before it
disappears, rather than the row vanishing the instant the hook fires.
The reducer never evicts: it is clock-free (§5.5), and a "remove after
N seconds visible" rule is inherently clock-driven, so eviction lives in
the owner (the Mac app). `MonitorState.reapCompleted` runs on a timer,
selects `completed` rows last touched before `now − grace` via the pure
`SessionLedger.staleCompletedIDs(before:)` projection, and removes each
through the pure `SessionLedger.evict(_:)` primitive (§5.5). This makes
one cleanup path serve both kinds — which matters because `SessionEnd`
is documented as unreliable (§4 item 8): turn-completed rows that never
receive a `SessionEnd` are reaped on exactly the same grace timer, and a
future process-liveness reconciler can drive the same `evict` surface.
`evict` is idempotent and unknown-session-tolerant: removing an
already-absent record is a no-op. A row that resumes (`session_started`
after completion) leaves `completed` and refreshes `updated_at`, so it
is excluded from the next sweep.

### 5.5 Reducer signature

The reducer is a pure method on a value type. The canonical signature
takes the record timestamp **explicitly** as a second parameter:

```swift
extension SessionLedger {
    /// Applies a single control event and returns the new ledger.
    /// Pure with respect to (event, timestamp); reads no clocks, no I/O.
    /// The timestamp is the envelope's `ts`.
    public func applying(_ event: ControlEvent, at timestamp: Date) -> SessionLedger

    /// In-place sibling for hot paths that already own a mutable ledger.
    public mutating func apply(_ event: ControlEvent, at timestamp: Date)
}
```

The explicit `at timestamp:` parameter is what keeps the reducer pure.
`ControlEvent` payloads carry **no clock of their own** — the wire `ts`
lives on the *envelope* (`HookEnvelope.ts`, §5.2), one level above the
event. Threading that `ts` in as a parameter, rather than reading
`Date()` inside the reducer, means `(ledger, event, ts) -> ledger'`
is a total function: the same inputs always produce the same output,
which is what makes replay, snapshot-diffing, and out-of-order handling
testable. The owner (the app's `AppModel`, or a replay harness) is the
only place that decides what "now" is; it passes the envelope's `ts`
straight through. An earlier draft of this section showed a
single-argument `apply(_:)`; that form is superseded by the
explicit-timestamp signature above, which is the one implemented in
`Sources/ControlCore/SessionLedger.swift`.

Properties we require:

- **Deterministic.** `(ledger, event, ts) -> ledger'` is a function. No
  hidden clocks. The supplied `ts` (the envelope's) is the time of record.
- **Idempotent for terminal events.** Replaying a `session_completed`
  of **either** `completion_kind` against a session already in
  `completed` is a no-op apart from refreshing the summary/`updated_at`
  — both kinds keep the row (‡), so neither resurrects nor double-frees
  it. The relay may re-send on reconnect; we lean on this. (The
  separate app-layer `evict` is likewise idempotent: a second eviction
  removes an already-absent record, a no-op.)
- **Out-of-order tolerant for late events.** A `focus_updated` (or
  other leaf) arriving after a `session_completed` of either kind is
  still merged onto the kept `completed` row — focus targets are useful
  even for completed sessions for "jump back to the terminal", and the
  stage stays `completed` (a leaf never re-opens a finished row). A
  fresh `session_started` re-opens the row in place, preserving its
  original `first_seen` (a resumed session). Only after the app-layer
  reaper has evicted a row does a subsequent leaf find no record and
  drop per the unknown-session rule.
- **Unknown session.** Any event whose `session_id` is not in the
  ledger and is not `session_started` is dropped with a debug log,
  not a crash.

User-driven mutations (the user clicks "Allow" in the app) are
modelled as the *adapter* synthesizing an `approval_resolved` event
and feeding it through `apply`. There is no second *event* surface for
user intent. This is the deliberate simplification over the prior art,
which has both `apply` and `resolvePermission/answerQuestion`.

The one mutation that is **not** an event is `evict(_:)` (and its
non-mutating sibling `evicting(_:)`): a Mac-local lifecycle action that
drops a finished row after its reflective-grace window (‡). It is
deliberately *not* a tenth `ControlEvent` — eviction never travels the
wire (the leaves don't get a vote on the Mac's local cleanup, and the
9-kind vocabulary, §5.3, stays frozen), and it is still pure and
clock-free, so the reducer's determinism guarantees hold. The clock
read that decides "the grace has elapsed" happens one level up, in the
owner (`MonitorState.reapCompleted`), exactly like the envelope `ts`
that feeds `apply`.

### 5.6 Session identity

Identity is a three-part composite string, joined by `:`:

```
<host>:<agent>:<agent_local_id>
```

- `<host>` — the relay-authenticated Mac identity. Prevents
  cross-host collisions when one user runs Claude on two machines.
- `<agent>` — the `AgentKind` rawValue (e.g., `claude_code`,
  `codex`, `cursor`).
- `<agent_local_id>` — whatever stable ID the agent's hook contract
  exposes. For Claude/Codex/Gemini it is the JSONL session UUID. For
  Cursor we use `conversation_id`; the `generation_id` belongs in
  `agent_payload`.

If an adapter cannot extract a stable ID from the agent (rare —
typically only the very first hook in a brand-new agent we have
not yet adapted), the **hook CLI** mints a fresh ULID on
`SessionStart` and persists it in a tiny on-disk map (keyed by pid
+ cwd) so subsequent hooks from the same process reuse it. The
crucial point: the hook is the only place that ever mints. The app
and reducer treat the ID as opaque.

This is a meaningful departure from the prior art, which lets each
agent's hook payload supply the ID and adds a host scope nowhere.

### 5.7 Hook → app framing

Two distinct framings, used for two distinct event classes:

1. **Fire-and-forget hooks** (`session_started`,
   `activity_progressed`, `session_completed`, `focus_updated`,
   `agent_metadata_merged`, and any `approval_resolved` /
   `choice_resolved` synthesized by an external answerer):

   Connection-per-event. The hook CLI:
   1. Connects to the local socket (or relay endpoint).
   2. Reads the `greeting`.
   3. Sends one `request` envelope with `expects_reply: false`.
   4. Closes the connection without waiting.

   Total wall time: typically < 5 ms. If anything in the chain
   fails — socket not present, connect refused, write blocked — the
   CLI exits 0 silently. The agent runs on. Fail-open.

2. **Round-trip hooks** (`approval_requested`, `choice_requested`):

   Connection-per-event but **long-lived**. The hook CLI:
   1. Connects.
   2. Reads `greeting`.
   3. Sends one `request` with `expects_reply: true` and a
      `deadline_ms` (default 24 h for approvals, 45 s for everything
      else that nominally wants a reply).
   4. Blocks reading from the socket until either (a) a `reply`
      envelope whose `reply_to` matches its request `id` arrives, or
      (b) the deadline elapses, or (c) the agent's own input is
      interrupted (the CLI listens for stdin EOF on a side
      channel).
   5. On reply: writes the directive's `agent_payload` to stdout in
      the agent's expected on-stdout JSON shape, then exits.
   6. On deadline or socket loss: exits silently (fail-open — agent
      proceeds as if the app never answered).

The hook CLI is therefore *stateless across invocations*; the
*connection* is short-lived for one class of events and long-lived
for the other. We do not keep a persistent agent-to-app channel —
each hook brings its own.

Observer clients (the app's own UI processes, plus eventually
Watch/Phone clients via the relay) connect once, register as
observers, read the `greeting`, and stream events for the life of
their process.

### 5.8 Failure-mode summary

| Failure                                       | Behavior                                              |
| --------------------------------------------- | ----------------------------------------------------- |
| App not running                               | Hook exits 0 in < 50 ms. Agent unaffected.            |
| App running, no observer subscribed           | Events buffered in `SessionLedger` for later catch-up.|
| Hook timeout on approval                      | Hook exits 0. Approval prompt remains in app until next event from agent (which will probably be a `Stop`, clearing it). |
| Relay drops mid-conversation                  | Connection-per-event: each new hook reconnects. Long-lived approval connections fall back to "no answer", which is treated as deny-by-omission at the agent layer. |
| Two Macs emit colliding `agent_local_id`s     | Identity composite (`host:agent:id`) keeps them separate. |

---

## 6. Open questions

1. **Large payloads.** Do we expect any single event to exceed, say,
   64 KB? If so, NDJSON is awkward; we'd want either chunking
   (`event.kind = "partial"` with `sequence`/`total`) or out-of-band
   blob upload. Bet now: cap events at 64 KB, document the cap,
   reject larger envelopes. Long tool outputs do not belong in the
   event stream.

2. **Reply ordering across reconnects.** If a hook's
   long-lived approval connection dies and reconnects, how does the
   reply find the new connection? Two options:
   (a) the reply is keyed by `approval_id` not by socket — the relay
   buffers replies until the matching `expects_reply` request
   arrives from any connection, with a TTL; (b) the hook CLI does
   not reconnect — it just exits and the agent reads "no answer".
   Option (b) is much simpler and probably correct given the
   24-hour timeout. Decide before relay work begins.

3. **Encryption boundary.** The greeting carries
   `schema_version` and `capabilities` in cleartext; should the
   `agent_payload` be encrypted end-to-end (relay sees only routing
   metadata)? Probably yes. This means the *adapter* on each end
   does the seal/open and the relay never inspects the agent
   payload. Confirm with the relay memo.

4. **Multi-host fan-out.** When the relay forwards an event from
   Mac A to a Watch client also subscribed to Mac B, do we expose
   the `host` field in the watch's UI, or do we silently merge by
   `(agent, session_id)`? Likely surface `host` as a session
   attribute so the user sees which Mac the agent runs on; document
   in the UI memo.

5. **Process liveness without `ps`.** The prior art relies on
   process polling to clean up stuck sessions (Claude's
   `SessionEnd` is unreliable per
   `docs/session-state-refactor.md` § 2). The relay cannot poll
   processes on the remote Mac. Options: (a) a local "heartbeat"
   side-process on each Mac emits `session_completed` with a
   synthetic "stale" reason when it notices a missing process;
   (b) a UI "Dismiss" button on session rows. Both, probably.

6. **Schema versioning policy.** When do we bump `v`? Proposal:
   only on additions or removals of *envelope*-level fields, or on
   removal of an event/request kind. Adding new optional fields to
   event payloads is non-breaking and lives under the same `v`. New
   event kinds: non-breaking from the *producer*'s side; consumers
   on older schemas drop unknown kinds. This needs a written
   policy before the first external adapter ships.

7. **Adapter ownership of `agent_payload` shape.** Each agent gets
   one adapter on each side (hook CLI and app). The adapter owns
   the Codable struct that mirrors the agent's hook contract.
   Question: do we version those per-agent struct shapes
   independently of `v`? Probably yes — each agent adapter
   carries its own `agent_payload_version` inside the payload, and
   the adapter on the receiving side reads it to decide which
   decoder to use. The relay never needs to know.

---

*End of memo.*
