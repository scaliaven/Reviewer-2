# Claude Code Hook Contract and Session-Storage Format

## Scope

This document is the authoritative reference for the public Claude Code hook
contract and on-disk session-storage layout that the control-tower monitor
consumes. It covers (1) every documented hook event, (2) the JSON shapes that
flow over stdin and stdout, (3) the `settings.json` registration format, (4)
exit-code / timeout / failure semantics, and (5) the path layout for session
transcript files at `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`. Only
material published on Anthropic's public Claude Code documentation is treated
as normative here; anything else is called out as an open question.

## Sources

All claims in this document trace to one of the following Anthropic-published
pages. URLs are the canonical post-redirect form as of fetch time.

- Hooks reference — `https://code.claude.com/docs/en/hooks`
  (originally requested as `https://docs.claude.com/en/docs/claude-code/hooks`,
  301 → `code.claude.com/docs/en/hooks`).
- Hooks guide — `https://code.claude.com/docs/en/hooks-guide`
  (originally `https://docs.claude.com/en/docs/claude-code/hooks-guide`).
- Settings — `https://code.claude.com/docs/en/settings`
  (originally `https://docs.claude.com/en/docs/claude-code/settings`).
- Agent SDK overview — `https://code.claude.com/docs/en/agent-sdk/overview`
  (originally `https://docs.claude.com/en/docs/claude-code/sdk`).
- Work with sessions — `https://code.claude.com/docs/en/agent-sdk/sessions`.
- Persist sessions to external storage —
  `https://code.claude.com/docs/en/agent-sdk/session-storage`.
- Run Claude Code programmatically — `https://code.claude.com/docs/en/headless`.

Inline citations below use the short form `(source: <url>)`. The alternate
path `https://docs.anthropic.com/en/docs/claude-code/hooks` requested by the
task was not exercised separately — the `docs.claude.com` host is the
documented public entry point and currently 301-redirects to
`code.claude.com/docs/en/hooks`.

---

## 1. Hook events

Each event below is documented by Anthropic at
`code.claude.com/docs/en/hooks` (the "Hook Events Summary" table) and at
`code.claude.com/docs/en/hooks-guide` (the "How hooks work" table). A
one-line purpose is given here; per-event input/output schemas are in
sections 3 and 4.

| Event | One-line purpose | Can block? |
| --- | --- | --- |
| `Setup` | Runs once per session when started with `--init-only`, `--init`, or `--maintenance` (CI / scripted preparation) | No |
| `SessionStart` | Runs once when a session begins or resumes | No |
| `InstructionsLoaded` | Fires when `CLAUDE.md` or `.claude/rules/*.md` files are loaded (at session start and on lazy load) | No |
| `UserPromptSubmit` | Fires when the user submits a prompt, before Claude processes it | Yes |
| `UserPromptExpansion` | Fires when a typed slash command or MCP prompt expands into a prompt, before it reaches Claude | Yes |
| `PreToolUse` | Fires before any tool call executes; can deny, allow, ask, defer, or rewrite the tool input | Yes |
| `PermissionRequest` | Fires when Claude Code is about to show an interactive permission dialog | Yes |
| `PermissionDenied` | Fires when a tool call is denied by the auto-mode classifier | No (but can return `retry: true`) |
| `PostToolUse` | Fires after a tool call succeeds | No (can issue `decision: "block"` for feedback) |
| `PostToolUseFailure` | Fires after a tool call fails | No (can issue `decision: "block"`) |
| `PostToolBatch` | Fires after a full batch of parallel tool calls resolves, before the next model call | Yes |
| `Notification` | Fires when Claude Code emits a notification (idle, permission prompt, auth events, MCP elicitation) | No |
| `MessageDisplay` | Fires while assistant message text is being displayed | No |
| `SubagentStart` | Fires when a subagent is spawned | No |
| `SubagentStop` | Fires when a subagent finishes | No |
| `TaskCreated` | Fires when a task is created via `TaskCreate` | Yes |
| `TaskCompleted` | Fires when a task is marked complete | Yes |
| `Stop` | Fires when Claude finishes responding (any normal turn end) | Yes |
| `StopFailure` | Fires when a turn ends due to an API error; output and exit code are ignored | No |
| `TeammateIdle` | Fires when an agent-team teammate is about to go idle | Yes |
| `PreCompact` | Fires before context compaction | Yes |
| `PostCompact` | Fires after context compaction completes | No |
| `CwdChanged` | Fires when the working directory changes (e.g., a `cd` command) | No |
| `FileChanged` | Fires when a watched file changes on disk; the `matcher` lists literal filenames separated by `|` | No |
| `WorktreeCreate` | Fires when a worktree is being created via `--worktree` or `isolation: "worktree"`; replaces default git behavior | Yes |
| `WorktreeRemove` | Fires when a worktree is being removed | No |
| `ConfigChange` | Fires when a configuration file changes during a session | Yes |
| `Elicitation` | Fires when an MCP server requests user input during a tool call | Yes |
| `ElicitationResult` | Fires after the user responds to an MCP elicitation | Yes |
| `SessionEnd` | Fires when a session terminates | No |

Citations: hook list and "Can block?" column —
`code.claude.com/docs/en/hooks` (Hook Events Summary table);
`code.claude.com/docs/en/hooks-guide` (How hooks work table).

Note on cardinality: Anthropic documents `Stop` as firing "whenever Claude
finishes responding, not only at task completion. They do not fire on user
interrupts. API errors fire `StopFailure` instead." (source:
`code.claude.com/docs/en/hooks-guide`, Limitations).

---

## 2. Common stdin payload

All command-type and HTTP-type hooks receive the same envelope on stdin
(command) or as the POST body (HTTP). The reference page lists this as
"Common Input Fields (All Events)" (source:
`code.claude.com/docs/en/hooks`).

```json
{
  "session_id": "string",
  "transcript_path": "string (path to conversation JSON)",
  "cwd": "string (current working directory)",
  "permission_mode": "default|plan|acceptEdits|auto|dontAsk|bypassPermissions",
  "hook_event_name": "string (event name)",
  "effort": {
    "level": "low|medium|high|xhigh|max"
  }
}
```

Conditionally present when the firing context is inside a subagent
(source: `code.claude.com/docs/en/hooks`):

```json
{
  "agent_id": "string (subagent identifier)",
  "agent_type": "string (agent name)"
}
```

Only on `SessionStart` (source: `code.claude.com/docs/en/hooks`):

```json
{
  "model": "string (model identifier)"
}
```

Field notes:

- `session_id` is the session UUID. The same value is the basename of the
  on-disk transcript file (see §5). (source:
  `code.claude.com/docs/en/hooks` plus
  `code.claude.com/docs/en/agent-sdk/sessions`.)
- `transcript_path` is an absolute filesystem path to the JSONL file the
  monitor would tail. Anthropic documents this as "path to conversation
  JSON" in the common-fields block. (source:
  `code.claude.com/docs/en/hooks`.)
- `permission_mode` is one of the documented modes:
  `default`, `plan`, `acceptEdits`, `auto`, `dontAsk`,
  `bypassPermissions` (source: `code.claude.com/docs/en/hooks`).
- `effort.level` carries the documented effort tiers `low`, `medium`,
  `high`, `xhigh`, `max` (source: `code.claude.com/docs/en/hooks`).

A minimal Bash `PreToolUse` example payload from the hooks guide:

```json
{
  "session_id": "abc123",
  "cwd": "/Users/sarah/myproject",
  "hook_event_name": "PreToolUse",
  "tool_name": "Bash",
  "tool_input": {
    "command": "npm test"
  }
}
```

(source: `code.claude.com/docs/en/hooks-guide`, "Hook input".)

---

## 3. Per-event stdin payloads

Each event extends the common envelope with event-specific fields. The
schemas below are quoted verbatim from the hooks reference (source:
`code.claude.com/docs/en/hooks`).

### 3.1 `Setup`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "Setup",
  "trigger": "init|maintenance"
}
```

### 3.2 `SessionStart`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "SessionStart",
  "source": "startup|resume|clear|compact",
  "model": "string"
}
```

Optional, when applicable: `agent_type` (set when `--agent` is used) and
`session_title` (existing title, if any).

### 3.3 `UserPromptSubmit`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "UserPromptSubmit",
  "prompt": "string (user's input text)"
}
```

### 3.4 `UserPromptExpansion`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "UserPromptExpansion",
  "expansion_type": "slash_command|mcp_prompt",
  "command_name": "string",
  "command_args": "string",
  "command_source": "string",
  "prompt": "string (full /command text)"
}
```

### 3.5 `PreToolUse`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PreToolUse",
  "tool_name": "string",
  "tool_input": {}
}
```

### 3.6 `PostToolUse`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PostToolUse",
  "tool_name": "string",
  "tool_input": {},
  "tool_use_id": "string",
  "tool_result": "string"
}
```

### 3.7 `PostToolUseFailure`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PostToolUseFailure",
  "tool_name": "string",
  "tool_input": {},
  "tool_use_id": "string",
  "error": "string"
}
```

### 3.8 `PermissionRequest`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PermissionRequest",
  "tool_name": "string",
  "tool_input": {}
}
```

### 3.9 `PermissionDenied`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PermissionDenied",
  "tool_name": "string",
  "tool_input": {},
  "denial_reason": "string"
}
```

### 3.10 `PostToolBatch`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "PostToolBatch",
  "tool_uses": [
    {
      "tool_name": "string",
      "tool_input": {},
      "tool_use_id": "string",
      "result": "string (or error field)"
    }
  ]
}
```

### 3.11 `Stop`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "permission_mode": "string",
  "hook_event_name": "Stop"
}
```

The hooks guide adds that a `stop_hook_active` boolean is present in the
JSON input when the current turn has already been continued by a previous
Stop hook block; well-behaved scripts check it and exit 0 to allow the
session to actually stop (source:
`code.claude.com/docs/en/hooks-guide`, "Stop hook hits the block cap").

### 3.12 `StopFailure`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "StopFailure",
  "error_type": "rate_limit|authentication_failed|oauth_org_not_allowed|billing_error|invalid_request|model_not_found|server_error|max_output_tokens|unknown",
  "error_message": "string"
}
```

Anthropic documents that `StopFailure` output and exit code are ignored
(source: `code.claude.com/docs/en/hooks-guide`, How hooks work table).

### 3.13 `SubagentStart`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "SubagentStart",
  "agent_id": "string",
  "agent_type": "string"
}
```

### 3.14 `SubagentStop`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "SubagentStop",
  "agent_id": "string",
  "agent_type": "string"
}
```

### 3.15 `TaskCreated`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "TaskCreated",
  "task_id": "string",
  "task_title": "string"
}
```

### 3.16 `TaskCompleted`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "TaskCompleted",
  "task_id": "string",
  "task_title": "string"
}
```

### 3.17 `TeammateIdle`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "TeammateIdle",
  "agent_id": "string",
  "agent_type": "string"
}
```

### 3.18 `Notification`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "Notification",
  "notification_type": "permission_prompt|idle_prompt|auth_success|elicitation_dialog|elicitation_complete|elicitation_response",
  "message": "string"
}
```

Matcher values for `Notification` listed in the hooks guide:

| Matcher | Fires when |
| --- | --- |
| `permission_prompt` | Claude needs you to approve a tool use |
| `idle_prompt` | Claude is done and waiting for your next prompt |
| `auth_success` | Authentication completes |
| `elicitation_dialog` | An MCP server opens an elicitation form |
| `elicitation_complete` | An MCP elicitation form is submitted or dismissed |
| `elicitation_response` | An MCP elicitation response is sent back to the server |

(source: `code.claude.com/docs/en/hooks-guide`, "Get notified when Claude
needs input".)

### 3.19 `MessageDisplay`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "MessageDisplay",
  "text": "string (message being displayed)"
}
```

### 3.20 `InstructionsLoaded`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "InstructionsLoaded",
  "file_path": "string (absolute path)",
  "memory_type": "User|Project|Local|Managed",
  "load_reason": "session_start|nested_traversal|path_glob_match|include|compact",
  "globs": ["array of patterns (optional, path_glob_match only)"],
  "trigger_file_path": "string (optional, lazy load only)",
  "parent_file_path": "string (optional, include load only)"
}
```

### 3.21 `ConfigChange`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "ConfigChange",
  "config_source": "user_settings|project_settings|local_settings|policy_settings|skills",
  "changed_fields": ["array of field names"]
}
```

### 3.22 `CwdChanged`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "CwdChanged",
  "previous_cwd": "string"
}
```

The CwdChanged context grants access to the `CLAUDE_ENV_FILE` environment
variable, which Claude Code subsequently executes as a script preamble
before each Bash command (source:
`code.claude.com/docs/en/hooks`,
`code.claude.com/docs/en/hooks-guide` "Reload environment when directory
or files change").

### 3.23 `FileChanged`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "FileChanged",
  "file_path": "string (absolute path)",
  "change_type": "created|modified|deleted"
}
```

The `FileChanged` matcher uses literal filenames separated by `|` (it is
**not** evaluated as a regex). `CLAUDE_ENV_FILE` is also available here.
(source: `code.claude.com/docs/en/hooks`,
`code.claude.com/docs/en/hooks-guide`.)

### 3.24 `PreCompact` / `PostCompact`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "PreCompact|PostCompact",
  "trigger": "manual|auto"
}
```

### 3.25 `Elicitation`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "Elicitation",
  "mcp_server": "string",
  "mcp_tool": "string",
  "elicitation": {
    "type": "form",
    "fields": []
  }
}
```

### 3.26 `ElicitationResult`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "ElicitationResult",
  "mcp_server": "string",
  "mcp_tool": "string",
  "user_response": {}
}
```

### 3.27 `WorktreeCreate`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "WorktreeCreate",
  "git_repo_path": "string",
  "worktree_name": "string",
  "commit_ref": "string (optional)"
}
```

Expected stdout for a successful `WorktreeCreate` command hook is the
absolute path of the created worktree; any non-zero exit fails creation
(source: `code.claude.com/docs/en/hooks`).

### 3.28 `WorktreeRemove`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "WorktreeRemove",
  "worktree_path": "string"
}
```

### 3.29 `SessionEnd`

```json
{
  "session_id": "string",
  "transcript_path": "string",
  "cwd": "string",
  "hook_event_name": "SessionEnd",
  "reason": "clear|resume|logout|prompt_input_exit|bypass_permissions_disabled|other"
}
```

---

## 4. Hook stdout / exit-code response contract

There are two ways for a command hook to communicate with Claude Code:
**exit codes** and **structured JSON on stdout**. They are mutually
exclusive — Anthropic explicitly warns: "Don't mix them: Claude Code
ignores JSON when you exit 2." (source:
`code.claude.com/docs/en/hooks-guide`, "Structured JSON output".)

### 4.1 Exit-code semantics

| Code | Meaning | JSON parsed? | Effect |
| --- | --- | --- | --- |
| `0` | Success | Yes | Normal flow; any JSON on stdout is processed. For `UserPromptSubmit`, `UserPromptExpansion`, and `SessionStart`, plain stdout is appended to Claude's context. |
| `2` | Blocking error | No | Blocks the action where blocking is supported (see §1 "Can block?"); stderr is shown to Claude as feedback. For non-blocking events (e.g., `SessionStart`, `Setup`, `Notification`) stderr is shown to the user and execution continues. |
| any other | Non-blocking error | No | The action proceeds. The transcript shows a `<hook name> hook error` notice followed by the first line of stderr; full stderr goes to the debug log. |

(source: `code.claude.com/docs/en/hooks-guide`, "Hook output" and "Read
input and return output"; `code.claude.com/docs/en/hooks`, "Exit Code
Semantics" table.)

### 4.2 Universal JSON output fields (exit 0)

Every event accepts these top-level fields (source:
`code.claude.com/docs/en/hooks`, "JSON Output Structure (Exit 0)"):

```json
{
  "continue": true,
  "stopReason": "string (shown when continue: false)",
  "suppressOutput": false,
  "systemMessage": "string (warning to user)",
  "terminalSequence": "string (escape sequence for notifications)"
}
```

Event-specific output is nested under `hookSpecificOutput`:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "EventName",
    "additionalContext": "string"
  }
}
```

### 4.3 Per-event decision shapes

Anthropic documents nine distinct response patterns
(source: `code.claude.com/docs/en/hooks`, "Decision Control Patterns").

**Pattern 1 — top-level `decision`** (applies to `UserPromptSubmit`,
`UserPromptExpansion`, `PostToolUse`, `PostToolUseFailure`,
`PostToolBatch`, `Stop`, `SubagentStop`, `ConfigChange`, `PreCompact`):

```json
{
  "decision": "block",
  "reason": "string"
}
```

**Pattern 2 — `PreToolUse`** (the most important shape for monitors,
because it controls `allow / deny / ask / defer` flow):

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "permissionDecision": "allow|deny|ask|defer",
    "permissionDecisionReason": "string",
    "modifiedInput": {},
    "additionalContext": "string"
  }
}
```

Semantics of `permissionDecision` values (source:
`code.claude.com/docs/en/hooks-guide`, "Structured JSON output"):

- `"allow"` — skip the interactive permission prompt. Deny and ask rules
  in settings still apply; a hook cannot override a `deny` rule.
- `"deny"` — cancel the tool call and feed `permissionDecisionReason`
  back to Claude.
- `"ask"` — show the permission prompt to the user as usual.
- `"defer"` — only valid in non-interactive `-p` mode; preserves the
  tool call so an Agent SDK wrapper can collect input and resume.

When multiple `PreToolUse` hooks return decisions, the most restrictive
wins: `deny` > `ask` > `allow`. `additionalContext` from every hook is
concatenated and passed to Claude (source:
`code.claude.com/docs/en/hooks-guide`, "Combine results from multiple
hooks"). When two hooks both return `modifiedInput`, "the last one to
finish wins" and order is non-deterministic; the docs explicitly advise
against having more than one hook modify the same tool's input (source:
`code.claude.com/docs/en/hooks-guide`, "Limitations").

**Pattern 3 — `PermissionRequest`**:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow|deny",
      "updatedInput": {}
    }
  }
}
```

An optional `updatedPermissions` array under `decision` can switch the
session's permission mode for that approval, e.g.:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PermissionRequest",
    "decision": {
      "behavior": "allow",
      "updatedPermissions": [
        { "type": "setMode", "mode": "acceptEdits", "destination": "session" }
      ]
    }
  }
}
```

`mode` accepts any documented permission mode (`default`,
`acceptEdits`, `bypassPermissions`, etc.). `bypassPermissions` only
applies if the session was launched with bypass mode already available
(via `--dangerously-skip-permissions`,
`--permission-mode bypassPermissions`,
`--allow-dangerously-skip-permissions`, or
`permissions.defaultMode: "bypassPermissions"`), and `destination` of
`"session"` does not persist it (source:
`code.claude.com/docs/en/hooks-guide`, "Auto-approve specific permission
prompts").

> **Implementation note — "Allow & don't ask again."** This
> `updatedPermissions` `setMode` is the *only* documented no-reprompt
> mechanism: the `decision` shape has **no** per-rule / per-tool
> "remember this exact call" output. So the island's third decision
> button maps to an `allow` + a session-scoped `setMode`
> (`mode: "acceptEdits"`, `destination: "session"`), which stops
> *edit-class* re-prompts for the rest of the session rather than
> whitelisting only the one command. The Mac
> (`MacSessionMonitor.reply` → `HookDirective`) and the remote edge
> (`hookmap.directive_body_from_resolved`) emit byte-identical bodies
> for the `allow_always` outcome. Because the contract is otherwise
> binary (`allow`/`deny`), the island surfaces exactly these three
> answers — there is no richer documented option set to render.

**Pattern 4 — `PermissionDenied`**:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "PermissionDenied",
    "retry": true
  }
}
```

**Pattern 5 — `Elicitation`**:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "Elicitation",
    "action": "accept|decline|cancel",
    "content": {}
  }
}
```

**Pattern 6 — `ElicitationResult`**:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "ElicitationResult",
    "action": "accept|decline|cancel",
    "content": {}
  }
}
```

**Pattern 7 — `WorktreeCreate`**:

Command hooks signal success by writing the absolute path to stdout and
exiting 0; HTTP hooks return the equivalent JSON:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "WorktreeCreate",
    "worktreePath": "/path/to/worktree"
  }
}
```

**Pattern 8 — `MessageDisplay`** (display-only, not written into the
transcript):

```json
{
  "hookSpecificOutput": {
    "hookEventName": "MessageDisplay",
    "displayContent": "string (shown on screen only)"
  }
}
```

**Pattern 9 — `SessionStart`**:

```json
{
  "hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "string",
    "initialUserMessage": "string",
    "sessionTitle": "string",
    "watchPaths": ["/absolute/path"],
    "reloadSkills": true
  }
}
```

Anthropic notes that `additionalContext` from `SessionStart` hooks is
saved to the transcript and reused on `--resume`; other mid-session
events produce fresh values each fire (source:
`code.claude.com/docs/en/hooks`, "Key Behavioral Details").

### 4.4 Other universal fields

- `continue: false` causes Claude to stop processing further actions for
  the current turn; `stopReason` is then shown to the user. (source:
  `code.claude.com/docs/en/hooks`, "JSON Output Structure".)
- `suppressOutput: true` hides the hook's stdout from the transcript.
- `systemMessage: "..."` raises a user-facing warning.
- `terminalSequence: "..."` only accepts OSC codes `0`, `1`, `2`, `9`,
  `99`, `777` and BEL — colors, cursor movement, and hyperlinks are
  rejected. (source: `code.claude.com/docs/en/hooks`, "Key Behavioral
  Details".)
- Output truncation: hook output strings (stdout, `additionalContext`,
  `systemMessage`, `terminalSequence`) are capped at 10,000 characters;
  excess is saved to a file, replaced with a preview + path. (source:
  `code.claude.com/docs/en/hooks`, "Output truncation".)

### 4.5 Prompt-based and agent-based hook responses

`type: "prompt"` and `type: "agent"` hooks do not use the exit-code
contract. They are constrained to a yes/no JSON shape returned by the
model:

```json
{ "ok": true }
```

or:

```json
{ "ok": false, "reason": "string" }
```

`ok: false` semantics by event (source:
`code.claude.com/docs/en/hooks-guide`, "Prompt-based hooks"):

- `Stop`, `SubagentStop`: `reason` is fed back to Claude so it keeps
  working.
- `PreToolUse`: the tool call is denied; `reason` is returned to Claude
  as the tool error.
- `PostToolUse`, `PostToolBatch`, `UserPromptSubmit`,
  `UserPromptExpansion`: the turn ends and `reason` appears in the chat
  as a warning line.

---

## 5. `settings.json` hook registration format

The `hooks` block lives in any of the four settings tiers Anthropic
documents (source: `code.claude.com/docs/en/hooks-guide`, "Configure hook
location"; `code.claude.com/docs/en/settings`):

| Location | Scope | Shareable |
| --- | --- | --- |
| `~/.claude/settings.json` | All projects | No |
| `.claude/settings.json` | Single project | Yes (committed) |
| `.claude/settings.local.json` | Single project | No (gitignored) |
| Managed policy settings | Organization-wide | Yes (admin-controlled) |
| Plugin `hooks/hooks.json` | When plugin is enabled | Yes |
| Skill/agent frontmatter | While the skill or agent is active | Yes |

Resolution order (low to high priority): user → project → local →
managed → plugin → skill/agent frontmatter (source:
`code.claude.com/docs/en/hooks`).

### 5.1 Top-level structure

```json
{
  "disableAllHooks": false,
  "hooks": {
    "EventName": [
      {
        "matcher": "string|regex|exact|a|b|c",
        "hooks": [
          {
            "type": "command",
            "command": "...",
            "if": "Bash(rm *)"
          }
        ]
      }
    ]
  }
}
```

(source: `code.claude.com/docs/en/hooks`, "Configuration Structure".)

### 5.2 Matcher evaluation

(source: `code.claude.com/docs/en/hooks`, "Matcher Patterns";
`code.claude.com/docs/en/hooks-guide`, "Filter hooks with matchers".)

| Pattern | Evaluated as | Example |
| --- | --- | --- |
| `"*"`, `""`, or field omitted | Match all | Fires on every occurrence of the event |
| Only `[a-zA-Z0-9_|]+` | Literal string or `|`-separated list | `Bash`, `Edit|Write` |
| Anything else | JavaScript regex | `^Notebook`, `mcp__memory__.*` |

What each event matches on is summarized in §1. `FileChanged` is the one
exception — its matcher is parsed as literal filenames separated by `|`,
not a regex.

MCP tools follow the naming `mcp__<server>__<tool>`. Wildcard examples
from the docs: `mcp__memory__.*` matches all tools from the `memory`
server; `mcp__.*__write.*` matches write tools across servers.

### 5.3 Hook handler types

All handler entries share the same envelope (source:
`code.claude.com/docs/en/hooks`, "Common Hook Handler Fields"):

```json
{
  "type": "command|http|mcp_tool|prompt|agent",
  "if": "permission rule syntax (optional, tool events only)",
  "timeout": 600,
  "statusMessage": "string (optional spinner message)",
  "once": true
}
```

Defaults for `timeout` (in seconds), from the same reference:

- `command`, `http`, `mcp_tool`: **600** (10 minutes).
- `prompt`: **30**.
- `agent`: **60**.
- For `UserPromptSubmit`, `command` / `http` / `mcp_tool` are lowered to
  **30**.

Note that the hooks guide ("Limitations") repeats: "`command`, `http`,
`mcp_tool`: 10 minutes. `UserPromptSubmit` lowers these to 30 seconds."

`once: true` is documented only on skill-frontmatter handlers, where it
runs once per session and then removes itself (source:
`code.claude.com/docs/en/hooks`, "Skill/Agent Frontmatter Hooks").

The `if` field is restricted to tool events (`PreToolUse`, `PostToolUse`,
`PostToolUseFailure`, `PermissionRequest`, `PermissionDenied`). It
accepts the same patterns as permission rules (e.g., `Bash(git *)`,
`Edit(*.ts)`). For compound shell commands like `npm test && git push`,
Claude Code evaluates each subcommand and fires the hook if any matches;
if a command is too complex to parse, the hook is fired. Requires Claude
Code v2.1.85 or later. (source: `code.claude.com/docs/en/hooks-guide`,
"Filter by tool name and arguments with the `if` field".)

#### 5.3.1 Command handler

```json
{
  "type": "command",
  "command": "string or path with ${CLAUDE_PROJECT_DIR}, ${CLAUDE_PLUGIN_ROOT}, ${CLAUDE_PLUGIN_DATA}",
  "args": ["array of strings (optional, enables exec form)"],
  "async": false,
  "asyncRewake": false,
  "shell": "bash|powershell"
}
```

- **Exec form** (when `args` is present): no shell is involved; the
  command is spawned directly and each `args` element is one argument
  exactly.
- **Shell form** (when `args` is absent): the `command` string is passed
  to a shell (`sh -c` on Unix; Git Bash or PowerShell on Windows).
- `async: true` runs in the background without blocking. `asyncRewake:
  true` also runs in the background but wakes Claude on exit code 2.

(source: `code.claude.com/docs/en/hooks`, "Command Handler" and "Key
Behavioral Details".)

#### 5.3.2 HTTP handler

```json
{
  "type": "http",
  "url": "string",
  "headers": {
    "Header-Name": "value with $VAR_NAME or ${VAR_NAME}"
  },
  "allowedEnvVars": ["VAR_NAME"]
}
```

Sends the JSON input as a POST body with
`Content-Type: application/json`. The response body uses the same JSON
shape as command stdout. Only variables listed in `allowedEnvVars` are
interpolated into header values; all other `$VAR` references resolve to
empty strings. (source: `code.claude.com/docs/en/hooks`, "HTTP Handler";
`code.claude.com/docs/en/hooks-guide`, "HTTP hooks".)

Related settings (source: `code.claude.com/docs/en/settings`):

- `allowedHttpHookUrls`: allowlist of URL patterns HTTP hooks may target,
  supporting `*` as wildcard.
- `httpHookAllowedEnvVars`: allowlist of environment variable names HTTP
  hooks may interpolate into headers.

#### 5.3.3 MCP tool handler

```json
{
  "type": "mcp_tool",
  "server": "string (configured MCP server name)",
  "tool": "string (tool name)",
  "input": {
    "key": "${tool_input.field_name}"
  }
}
```

#### 5.3.4 Prompt handler

```json
{
  "type": "prompt",
  "prompt": "string with $ARGUMENTS placeholder",
  "model": "string (optional, defaults to fast model)"
}
```

The model is constrained to a yes/no JSON response (see §4.5).

#### 5.3.5 Agent handler

```json
{
  "type": "agent",
  "prompt": "string with $ARGUMENTS placeholder",
  "model": "string (optional)"
}
```

Agent hooks are flagged experimental: "Agent hooks are experimental.
Behavior and configuration may change in future releases." Default
timeout 60 seconds; up to 50 tool-use turns (source:
`code.claude.com/docs/en/hooks-guide`, "Agent-based hooks").

### 5.4 Worked example

The hooks reference gives this end-to-end example (source:
`code.claude.com/docs/en/hooks`, "Complete Configuration Example"):

```json
{
  "disableAllHooks": false,
  "hooks": {
    "SessionStart": [
      {
        "matcher": "startup",
        "hooks": [
          {
            "type": "command",
            "command": "${CLAUDE_PROJECT_DIR}/.claude/hooks/load-context.sh",
            "args": [],
            "timeout": 30
          }
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "${CLAUDE_PROJECT_DIR}/.claude/hooks/validate-bash.sh",
            "if": "Bash(rm *)",
            "timeout": 10
          },
          {
            "type": "prompt",
            "prompt": "Is this command safe? Input: $ARGUMENTS",
            "model": "claude-opus-4-1"
          }
        ]
      },
      {
        "matcher": "mcp__memory__.*",
        "hooks": [
          {
            "type": "http",
            "url": "http://localhost:8080/hooks/memory-ops",
            "headers": { "Authorization": "Bearer $API_TOKEN" },
            "allowedEnvVars": ["API_TOKEN"]
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          {
            "type": "mcp_tool",
            "server": "security_scanner",
            "tool": "scan_file",
            "input": { "path": "${tool_input.file_path}" }
          }
        ]
      }
    ],
    "UserPromptSubmit": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "echo 'Prompt logged' >> ~/prompts.log",
            "async": true
          }
        ]
      }
    ],
    "SessionEnd": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "rm",
            "args": ["-rf", "${CLAUDE_PLUGIN_DATA}/temp"]
          }
        ]
      }
    ]
  }
}
```

### 5.5 Skill / agent frontmatter form

(source: `code.claude.com/docs/en/hooks`, "Skill/Agent Frontmatter
Hooks".)

```yaml
---
name: secure-operations
description: Operations with security checks
hooks:
  PreToolUse:
    - matcher: "Bash"
      hooks:
        - type: command
          command: "./scripts/security-check.sh"
          once: true
---
# Skill content here
```

`once: true` runs the handler once per session and then removes itself
(skill frontmatter only).

### 5.6 Disable & override settings

(source: `code.claude.com/docs/en/hooks`, "Configuration Structure" /
"Key Behavioral Details"; `code.claude.com/docs/en/settings`,
"Hooks Configuration".)

- `disableAllHooks: true` disables every hook and the custom status
  line.
- `allowManagedHooksOnly: true` (managed settings only) loads only
  managed, SDK, and plugin hooks; user, project, and local hooks are
  blocked. Plugins listed in `enabledPlugins` remain force-enabled.
- Settings file watcher: direct edits to `.claude/settings.json` and
  `.claude/settings.local.json` are picked up automatically; a session
  restart forces a full reload.

### 5.7 Environment variables visible to hooks

Always present (source: `code.claude.com/docs/en/hooks`, "Environment
Variables"):

- `CLAUDE_PROJECT_DIR` — project root.
- `CLAUDE_PLUGIN_ROOT` — plugin installation directory.
- `CLAUDE_PLUGIN_DATA` — plugin persistent data directory.
- `CLAUDE_CODE_REMOTE` — `"true"` in the web client, unset in CLI.
- `CLAUDE_EFFORT` — effort level (`low`, `medium`, `high`, `xhigh`,
  `max`).
- Parent process environment.

Conditionally present:

- `CLAUDE_ENV_FILE` — path to persist environment variable mutations.
  Available only inside `SessionStart`, `Setup`, `CwdChanged`, and
  `FileChanged` hooks; Claude Code reads it and runs it as a script
  preamble before each Bash command.

The settings page additionally lists global environment-variable knobs
the monitor can rely on (source:
`code.claude.com/docs/en/settings`):

- `CLAUDE_CODE_ENABLE_TELEMETRY`
- `OTEL_METRICS_EXPORTER`
- `CLAUDE_CODE_SKIP_PROMPT_HISTORY` — disables transcript writes
  entirely (relevant for monitor false-negatives).
- `CLAUDE_CODE_DISABLE_AUTO_MEMORY`
- `CLAUDE_CODE_DISABLE_THINKING`
- `CLAUDE_CODE_API_KEY_HELPER_TTL_MS`
- `CLAUDE_CODE_EFFORT_LEVEL`
- `CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY`
- `CLAUDE_CODE_DISABLE_AGENT_VIEW`
- `CLAUDE_CODE_DISABLE_WORKFLOWS`
- `CLAUDE_CODE_USE_POWERSHELL_TOOL`
- `CLAUDE_CODE_NO_FLICKER`
- `DISABLE_AUTOUPDATER`
- `NO_COLOR` / `FORCE_COLOR`
- `ANTHROPIC_MODEL`

### 5.8 Other settings the monitor should know about

(source: `code.claude.com/docs/en/settings`.)

- `cleanupPeriodDays` — default `30`, minimum `1`. Controls when local
  session transcripts are swept under `CLAUDE_CONFIG_DIR`.
- `persistSession: false` / `--no-session-persistence` /
  `CLAUDE_CODE_SKIP_PROMPT_HISTORY` — disable transcript writes.
- `apiKeyHelper`, `permissions`, `hooks`, `env`: reload without
  restart.
- `model`, `outputStyle`: require restart (or `/clear` for
  `outputStyle`).

---

## 6. Session transcript file layout

### 6.1 Path

Sessions are persisted to:

```
~/.claude/projects/<encoded-cwd>/<session-id>.jsonl
```

Where `<encoded-cwd>` is "the absolute working directory with every
non-alphanumeric character replaced by `-` (so `/Users/me/proj` becomes
`-Users-me-proj`)." (source: `code.claude.com/docs/en/agent-sdk/sessions`,
the Resume-by-ID Tip block, also restated in
`code.claude.com/docs/en/agent-sdk/sessions` "Resume across hosts".)

The session-storage adapter doc reaffirms: "By default, the SDK writes
session transcripts to JSONL files under `~/.claude/projects/` on the
local filesystem" and that the `subpath` key follows the on-disk layout,
e.g. `subagents/agent-<id>` for subagent transcripts (source:
`code.claude.com/docs/en/agent-sdk/session-storage`, "The `SessionStore`
interface").

The hook envelope's `transcript_path` field is the absolute path to this
file (source: `code.claude.com/docs/en/hooks`, "Common Input Fields";
restated informally in `code.claude.com/docs/en/hooks-guide`).

`CLAUDE_CONFIG_DIR` can relocate this tree; the SDK doc notes "If you
want the local copy to be ephemeral, point `CLAUDE_CONFIG_DIR` at a temp
directory in `options.env`" (source:
`code.claude.com/docs/en/agent-sdk/session-storage`, "Dual-write
architecture").

### 6.2 File format

The file is JSON Lines: one JSON object per line, append-only. The
hooks guide's "Hook input" section shows that the file is conceptually a
sequence of transcript entries (source:
`code.claude.com/docs/en/hooks-guide`).

The session-storage adapter doc gives the SDK's interface contract
that any conforming store must satisfy. Entries are passed as
`SessionStoreEntry`, which the doc defines as "a `{ type: string; ... }`
object" and instructs adapters to "Treat them as opaque JSON-safe
values: persist them in order and return them from `load` in the same
order. `load` must return entries that are deep-equal to what was
appended" (source:
`code.claude.com/docs/en/agent-sdk/session-storage`, "Write your own
adapter").

This is the strongest ordering guarantee Anthropic publishes: **entries
are persisted and returned in append order**, with deep equality (not
byte equality) required.

### 6.3 Documented per-line fields

Anthropic's public docs describe `SessionStoreEntry` only as
`{ type: string; ... }` plus an instruction to treat them as opaque
JSON. **The full per-line schema is not publicly specified.**

The fields a monitor can rely on from Anthropic documentation alone are:

- `type: string` — the entry discriminator (e.g., user / assistant /
  tool_use / tool_result / system). The exact enumeration is not
  enumerated in the docs reviewed. (source:
  `code.claude.com/docs/en/agent-sdk/session-storage`, "Write your own
  adapter".)
- The `session_id` field referenced in the hook envelope corresponds to
  the basename of the file; resuming requires `cwd` and `session_id` to
  match. (source:
  `code.claude.com/docs/en/agent-sdk/sessions`, "Capture the session
  ID" and "Resume across hosts".)

The `forkSession` section of the session-storage page states that forking
"reads the source entries, rewrites every `sessionId` field and remaps
message UUIDs" (source:
`code.claude.com/docs/en/agent-sdk/session-storage`, "`forkSession` is
not a byte copy"). This is the only public-docs reference to the
existence of `sessionId` and message UUID fields inside the entries
themselves. Anthropic does not publish the names of those UUID fields or
their relationships.

### 6.4 Compaction interaction

Auto-compaction rewrites the linked message chain that the agent sees on
resume. The raw on-disk log retains pre-compaction entries plus a
post-compaction summary; the agent loads only the compacted chain.
"`getSessionMessages` returns the linked message chain the agent would
see on resume. After auto-compaction, earlier turns are replaced by a
summary, so a session whose store holds 503 raw entries may return 18
messages from `getSessionMessages`. For the full raw history, including
pre-compaction turns and metadata entries, call `store.load(key)`
directly." (source:
`code.claude.com/docs/en/agent-sdk/session-storage`,
"`getSessionMessages` returns the post-compaction chain".)

For a monitor that tails the JSONL directly, this means:

1. Compaction does not truncate the file — older lines remain on disk.
2. A monitor that wants to reconstruct what the model actually sees on
   resume needs to apply the same compaction logic the SDK does, or use
   `getSessionMessages` / `get_session_messages`.

### 6.5 What hooks vs. transcript writes coordinate

Anthropic explicitly states that hooks communicate with Claude Code "through
stdout, stderr, and exit codes only. They cannot trigger `/` commands or
tool calls" (source: `code.claude.com/docs/en/hooks-guide`,
"Limitations"). For a monitor this means:

- Hooks are the canonical real-time event source — they fire before the
  transcript line is written for `PreToolUse` and after for `PostToolUse`.
- The transcript file is the canonical durable record.
- The Anthropic docs do **not** specify an ordering guarantee between
  "a `PostToolUse` hook fires" and "the corresponding line lands in
  `<session-id>.jsonl`". (See §8.)

### 6.6 Subagent transcripts

"Subagent transcripts are mirrored under
`subpath: "subagents/agent-<id>"`." (source:
`code.claude.com/docs/en/agent-sdk/session-storage`, "Subagent
transcripts".) That subpath is documented as opaque key suffix; a
monitor reading raw files can expect a parallel subdirectory of
per-subagent JSONL files under each session.

Messages produced inside a subagent's context expose a
`parent_tool_use_id` field that ties them back to the spawning agent's
tool call (source: `code.claude.com/docs/en/agent-sdk/overview`,
"Subagents" tab).

---

## 7. Failure-mode semantics

### 7.1 Timeout

- Default timeout per hook handler (source:
  `code.claude.com/docs/en/hooks`):
  - `command`, `http`, `mcp_tool`: 600 seconds (10 minutes).
  - `prompt`: 30 seconds.
  - `agent`: 60 seconds.
  - On `UserPromptSubmit` specifically: command/http/mcp_tool are
    lowered to 30 seconds.
- A timed-out hook is treated as a non-blocking error: "stderr logged.
  Exception: blocking events exit to nearest checkpoint." (source:
  `code.claude.com/docs/en/hooks`, "Failure Modes and Timeouts".)

### 7.2 Non-zero exit

- Exit 0 with valid JSON → JSON output processed (source:
  `code.claude.com/docs/en/hooks`).
- Exit 0 with invalid JSON → non-blocking error; stderr logged.
- Exit 2 → blocking error; stderr shown to Claude; any JSON ignored.
- Exit 1, 3+ → non-blocking error; stderr logged, with the first line
  surfaced in the transcript as a `<hook name> hook error` notice
  (source: `code.claude.com/docs/en/hooks-guide`, "Read input and return
  output" + "Hook error in output").

### 7.3 HTTP-handler-specific failures

(source: `code.claude.com/docs/en/hooks`, "Failure Modes and Timeouts".)

- Non-2xx response → non-blocking error; execution continues.
- Connection failure → non-blocking error.
- HTTP timeout → non-blocking error.
- "HTTP status codes alone cannot block actions." To block, the response
  body must use the documented JSON output format (source:
  `code.claude.com/docs/en/hooks-guide`, "HTTP hooks").

### 7.4 MCP-handler-specific failures

- MCP server not connected → non-blocking error (the hook produces an
  error message).
- MCP tool returns `isError: true` → non-blocking error.

(source: `code.claude.com/docs/en/hooks`, "Failure Modes and Timeouts".)

### 7.5 Missing or non-executable hook

The hooks guide's "Hook error in output" section documents the
diagnostic flow: a script that fails to spawn (e.g., the path is wrong
or the file is not executable) yields a `command not found` stderr line
and a non-zero exit code, which Claude Code treats as a non-blocking
error. Anthropic's recommended fixes:

- Use absolute paths or `${CLAUDE_PROJECT_DIR}` to reference scripts.
- Use the `args` (exec) form to avoid shell quoting.
- Install missing dependencies (e.g., `jq`).
- `chmod +x` the script.

(source: `code.claude.com/docs/en/hooks-guide`, "Hook error in output".)

A subtler failure documented in the guide: when a shell-form command
hook sources a profile (`~/.zshrc`, `~/.bashrc`) that has an
unconditional `echo`, the profile's output is prepended to the hook's
JSON, breaking parsing. The recommended workaround is to wrap the echo
in an interactive-shell guard `if [[ $- == *i* ]]; then ... fi` (source:
`code.claude.com/docs/en/hooks-guide`, "JSON validation failed").

### 7.6 Block-cap for `Stop` hooks

"Claude Code overrides a Stop hook after it blocks 8 times in a row
without progress." A Stop hook script that doesn't want to be overridden
should parse `stop_hook_active` from its stdin and exit 0 once it has
already triggered a continuation. The cap is configurable via
`CLAUDE_CODE_STOP_HOOK_BLOCK_CAP` (source:
`code.claude.com/docs/en/hooks-guide`, "Stop hook hits the block cap").

### 7.7 Parallel-fire semantics

- "When an event fires, all matching hooks run in parallel, and
  identical hook commands are automatically deduplicated."
- "When multiple hooks match the same event, every hook's command runs
  to completion before Claude Code merges the results. One hook
  returning `deny` does not stop sibling hooks from executing."
- For `PreToolUse` permission decisions, the most restrictive wins:
  `deny` > `ask` > `allow`.
- `additionalContext` is concatenated across all matching hooks.
- When two `PreToolUse` hooks both return `modifiedInput`, "the last
  one to finish wins. Since hooks run in parallel, the order is
  non-deterministic. Avoid having more than one hook modify the same
  tool's input."

(source: `code.claude.com/docs/en/hooks-guide`, "Combine results from
multiple hooks" and "Limitations".)

### 7.8 Permission-mode interaction

- "PreToolUse hooks fire before any permission-mode check. A hook that
  returns `permissionDecision: "deny"` blocks the tool even in
  `bypassPermissions` mode or with `--dangerously-skip-permissions`."
- "The reverse is not true: a hook returning `"allow"` does not bypass
  deny rules from settings. Hooks can tighten restrictions but not
  loosen them past what permission rules allow."

(source: `code.claude.com/docs/en/hooks-guide`, "Hooks and permission
modes".)

### 7.9 Non-interactive-mode caveats

- `PermissionRequest` hooks do not fire in non-interactive `-p` mode.
  Automation should use `PreToolUse` hooks instead.
- The `permissionDecision: "defer"` value is only valid in
  non-interactive mode.

(source: `code.claude.com/docs/en/hooks-guide`, "Limitations";
`code.claude.com/docs/en/hooks-guide`, "Structured JSON output".)

### 7.10 Debugging surface

- "The transcript view, toggled with `Ctrl+O`, shows a one-line summary
  for each hook that fired: success is silent, blocking errors show
  stderr, and non-blocking errors show a `<hook name> hook error`
  notice followed by the first line of stderr."
- Start Claude Code with `claude --debug-file /tmp/claude.log` to write
  full execution details to a known path; `/debug` mid-session enables
  logging and reports the log path.
- The `/hooks` command opens a read-only browser of every configured
  hook grouped by event.

(source: `code.claude.com/docs/en/hooks-guide`, "Debug techniques" and
"`/hooks` shows no hooks configured".)

---

## 8. Open questions

The following points were not resolved from Anthropic's public docs and
will need an additional empirical or follow-up source before the
monitor relies on them.

1. **Per-line JSONL schema.** Anthropic explicitly documents
   `SessionStoreEntry` as "a `{ type: string; ... }` object" and
   instructs adapters to "treat them as opaque JSON-safe values"
   (source: `code.claude.com/docs/en/agent-sdk/session-storage`). The
   names of the user / assistant / tool_use / tool_result entry types,
   their nested `message` fields, and the exact spelling of
   `uuid` / `parentUuid` / `timestamp` / `cwd` / `gitBranch` fields are
   **not** part of Anthropic's published contract. The
   `forkSession` paragraph implies that a `sessionId` field and some
   form of message UUIDs do exist inside entries, but the names and
   types are not documented. Anthropic's docs don't specify this;
   assumption needed.

2. **Ordering between hook fire and transcript write.** The hooks
   reference says hooks "communicate through stdout, stderr, and exit
   codes only" and the session-storage doc says the local file is the
   first writer. Whether a `PostToolUse` hook is guaranteed to fire
   before, after, or concurrently with the corresponding transcript
   line being flushed is not stated. Anthropic's docs don't specify
   this; assumption needed.

3. **Whether `transcript_path` always exists at hook time.** The hooks
   reference uses the path verbatim in the common envelope and the
   session-storage doc says local writes happen first, but there is no
   explicit statement that the file is guaranteed to exist when the
   hook process is spawned. Anthropic's docs don't specify this;
   assumption needed.

4. **`type` enumeration for entries.** No public list of
   `SessionStoreEntry.type` values is published. Anthropic's docs don't
   specify this; assumption needed.

5. **Subagent transcript line schema.** The session-storage doc
   confirms subagent transcripts live under `subpath:
   "subagents/agent-<id>"` and the SDK overview confirms a
   `parent_tool_use_id` exists on messages inside subagent contexts.
   Whether subagent transcript lines share the main transcript's line
   schema or differ is not documented. Anthropic's docs don't specify
   this; assumption needed.

6. **`PostCompact` payload completeness.** The hooks reference shares
   one schema for both `PreCompact` and `PostCompact`
   (`{ trigger: manual|auto }`). Whether `PostCompact` carries any
   summary text or message-replacement metadata is not documented.
   Anthropic's docs don't specify this; assumption needed.

7. **`once: true` on non-skill handlers.** The docs only describe
   `once: true` semantics under skill-frontmatter handlers
   (source: `code.claude.com/docs/en/hooks`, "Skill/Agent Frontmatter
   Hooks"), even though it is listed in the universal handler envelope.
   Whether it has any effect on `settings.json`-registered handlers is
   not stated. Anthropic's docs don't specify this; assumption needed.

8. **Whether `transcript_path` follows session renames / tags.** The
   sessions doc describes `renameSession` and `tagSession` SDK
   functions but does not state whether either changes the on-disk
   `<session-id>.jsonl` filename or only metadata. Anthropic's docs
   don't specify this; assumption needed.

9. **Behavior of `transcript_path` with a custom `SessionStore`.**
   The session-storage doc says local writes still happen ("The Claude
   Code subprocess always writes to local disk first"), so the
   `transcript_path` presumably continues to point at the local file —
   but the docs do not say so explicitly. Anthropic's docs don't
   specify this; assumption needed.

10. **Exact set of `Notification` matcher values.** The hooks reference
    table lists `permission_prompt|idle_prompt|auth_success|elicitation_dialog|elicitation_complete|elicitation_response`,
    and the hooks guide repeats the same six. Whether `Notification`
    can fire with other `notification_type` values not yet documented
    (e.g., `compaction_finished`) is not stated. Anthropic's docs
    don't specify this; assumption needed.
