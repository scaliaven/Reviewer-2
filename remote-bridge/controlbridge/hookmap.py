"""Claude hook payload → `ControlEvent` mapping for the edge.

The Python sibling of the Swift ``HookEventMapper``. The edge forwards a remote
agent's activity to the Mac as the SAME `ControlEvent` vocabulary the local Mac
produces (ssh-bridge.md §5.6), so the Mac's one reducer ingests a remote
session identically to a local one. This module is the agent-specific adapter:
it knows Claude's hook taxonomy + payload shapes (docs/spec/hooks.md §2-§3) and
turns each delivery into a `ControlEvent` envelope via
:mod:`controlbridge.forward` builders. Pure and unit-testable; the daemon's
socket loop calls it.

It also maps a resolved decision back the other way
(:func:`directive_body_from_resolved`): an ``approval_resolved`` event the Mac
sends down becomes the normalized ``{"behavior": …}`` body the hook shim shapes
into Claude's stdout (mirroring the Mac's ``HookDirective`` / the shim's
``_shape_directive``).
"""

from __future__ import annotations

from typing import Any

from controlbridge import forward
from controlbridge.envelope import Envelope

__all__ = [
    "ROUND_TRIP_EVENTS",
    "expects_reply",
    "hook_to_event",
    "directive_body_from_resolved",
    "seal_hook",
    "directive_from_frame",
    "tool_summary",
    "affected_path",
    "tool_body",
    "session_title",
    "project_name",
]

# Mirror of the Swift `HookEventMapper.roundTripEvents` and the shim's
# `ROUND_TRIP_EVENTS`: only PermissionRequest blocks the agent for a decision.
ROUND_TRIP_EVENTS = frozenset({"PermissionRequest"})


def expects_reply(agent_event: str) -> bool:
    """Whether a hook event blocks the agent for a directive."""
    return agent_event in ROUND_TRIP_EVENTS


def tool_summary(tool: str, tool_input: dict[str, Any]) -> str:
    """One-line summary of a tool call (mirror of the Swift mapper)."""
    command = tool_input.get("command")
    if isinstance(command, str):
        return f"`{command}`"
    file_path = tool_input.get("file_path")
    if isinstance(file_path, str):
        return f"{tool} {file_path}"
    url = tool_input.get("url")
    if isinstance(url, str):
        return f"{tool} {url}"
    return f"wants to run {tool}"


def affected_path(tool_input: dict[str, Any]) -> str | None:
    """The filesystem path a tool call touches, when discernible."""
    for key in ("file_path", "path", "notebook_path"):
        value = tool_input.get(key)
        if isinstance(value, str):
            return value
    return None


# --- Session naming (Issue 1) — mirror of the Swift mapper's fallback chain.


def project_name(agent_payload: dict[str, Any]) -> str | None:
    """The project folder name (last path component of ``cwd``), when present.

    ``cwd`` is a documented common hook field (docs/spec/hooks.md §2).
    """
    cwd = agent_payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        return None
    name = cwd.rstrip("/").rsplit("/", 1)[-1]
    return name or None


def session_title(agent_payload: dict[str, Any], *, fallback_id: str) -> str:
    """A human-meaningful session title, mirroring the Swift fallback chain:
    ``session_title`` (the renamed title) → ``cwd`` basename → the raw id.
    """
    title = agent_payload.get("session_title")
    if isinstance(title, str) and title:
        return title
    project = project_name(agent_payload)
    if project is not None:
        return project
    return fallback_id


# --- Expanded "what you're approving" body (Issue 4) — mirror of Swift toolBody.

_BODY_MAX_LINES = 20
_BODY_MAX_CHARS = 2_000
_BODY_LINE_CHARS = 200
_BODY_MAX_EDITS = 3


def _split_lines(text: str) -> list[str]:
    """Split on newlines, keeping empty lines (mirror of Swift ``splitLines``)."""
    return text.split("\n")


def _diff_lines(old: Any, new: Any) -> list[str]:
    """``- old`` / ``+ new`` lines for an edit; blank halves skipped."""
    out: list[str] = []
    if isinstance(old, str) and old:
        out += [f"- {line}" for line in _split_lines(old)]
    if isinstance(new, str) and new:
        out += [f"+ {line}" for line in _split_lines(new)]
    return out


def _clamp_body(lines: list[str]) -> str | None:
    """Apply the per-line, line-count, and total-char caps (mirror of ``clamp``)."""
    if not lines:
        return None
    clipped = [
        (line[:_BODY_LINE_CHARS] + "…") if len(line) > _BODY_LINE_CHARS else line
        for line in lines[:_BODY_MAX_LINES]
    ]
    if len(lines) > _BODY_MAX_LINES:
        clipped.append(f"… (+{len(lines) - _BODY_MAX_LINES} more lines)")
    text = "\n".join(clipped)
    if len(text) > _BODY_MAX_CHARS:
        text = text[:_BODY_MAX_CHARS] + "…"
    return text or None


def tool_body(tool: str, tool_input: dict[str, Any]) -> str | None:
    """A bounded, multi-line detail of a tool call for the expanded view, or
    ``None`` when the one-line summary already says everything. Mirror of the
    Swift ``HookEventMapper.toolBody`` over Claude's documented tool inputs.
    """
    if not tool_input:
        return None
    lines: list[str] = []

    command = tool_input.get("command")
    edits = tool_input.get("edits")
    content = tool_input.get("content")
    new_source = tool_input.get("new_source")
    url = tool_input.get("url")
    query = tool_input.get("query")

    if isinstance(command, str):  # Bash
        desc = tool_input.get("description")
        if isinstance(desc, str) and desc:
            lines.append(f"# {desc}")
        lines += _split_lines(command)
    elif isinstance(edits, list):  # MultiEdit
        path = tool_input.get("file_path")
        if isinstance(path, str):
            lines.append(path)
        shown = [e for e in edits if isinstance(e, dict)][:_BODY_MAX_EDITS]
        for i, edit in enumerate(shown):
            if i > 0:
                lines.append("")
            lines += _diff_lines(edit.get("old_string"), edit.get("new_string"))
        extra = len(edits) - min(len(edits), _BODY_MAX_EDITS)
        if extra > 0:
            lines.append(f"… (+{extra} more edits)")
    elif "old_string" in tool_input or "new_string" in tool_input:  # Edit
        path = tool_input.get("file_path")
        if isinstance(path, str):
            lines.append(path)
        lines += _diff_lines(tool_input.get("old_string"), tool_input.get("new_string"))
    elif isinstance(content, str) or isinstance(new_source, str):  # Write / NotebookEdit
        path = tool_input.get("file_path") or tool_input.get("notebook_path")
        if isinstance(path, str):
            lines.append(path)
        body_text = content if isinstance(content, str) else new_source
        lines += [f"+ {line}" for line in _split_lines(body_text)]
    elif isinstance(url, str):  # WebFetch
        lines.append(url)
        prompt = tool_input.get("prompt")
        if isinstance(prompt, str):
            lines.append(prompt)
    elif isinstance(query, str):  # WebSearch
        lines.append(query)

    return _clamp_body(lines)


def _local_id(session_id: str) -> str:
    """The agent-local segment of a `host:agent:local` composite id."""
    parts = session_id.split(":", 2)
    return parts[2] if len(parts) == 3 else session_id


def hook_to_event(
    agent_payload: dict[str, Any],
    *,
    session_id: str,
    request_id: str,
    host: str | None = None,
) -> Envelope | None:
    """Map one Claude hook delivery to a `ControlEvent` envelope, or ``None``.

    ``session_id`` is the composite ``host:agent:local`` identity the daemon
    builds; ``request_id`` (unique per delivery) becomes the ``approval_id`` so
    a decision binds back to the exact in-flight approval (protocol.md §5.8).
    """
    event = str(agent_payload.get("hook_event_name") or "")

    if event == "SessionStart":
        project = project_name(agent_payload)
        source = agent_payload.get("source")
        if project is not None:
            summary = f"started in {project}"
        elif isinstance(source, str):
            summary = f"started ({source})"
        else:
            summary = "started"
        return forward.session_started_event(
            session_id=session_id,
            title=session_title(agent_payload, fallback_id=_local_id(session_id)),
            summary=summary, host=host)

    if event in ("PreToolUse", "PermissionRequest"):
        tool = agent_payload.get("tool_name")
        tool = tool if isinstance(tool, str) else "a tool"
        tool_input = agent_payload.get("tool_input")
        tool_input = tool_input if isinstance(tool_input, dict) else {}
        return forward.approval_requested_event(
            session_id=session_id, approval_id=request_id,
            title=f"Run {tool}", summary=tool_summary(tool, tool_input),
            affected_path=affected_path(tool_input),
            body=tool_body(tool, tool_input), host=host)

    if event in ("PostToolUse", "PostToolUseFailure"):
        tool = agent_payload.get("tool_name")
        tool = tool if isinstance(tool, str) else "tool"
        verb = "finished" if event == "PostToolUse" else "failed"
        return forward.activity_progressed_event(
            session_id=session_id, summary=f"{tool} {verb}", host=host)

    if event == "UserPromptSubmit":
        return forward.activity_progressed_event(
            session_id=session_id, summary="Prompt submitted", host=host)

    if event == "Notification":
        message = agent_payload.get("message")
        message = message if isinstance(message, str) else "Notification"
        return forward.activity_progressed_event(
            session_id=session_id, summary=message, host=host)

    if event in ("Stop", "SubagentStop", "StopFailure"):
        return forward.session_completed_event(
            session_id=session_id, summary="Turn ended", completion_kind="turn",
            host=host)

    if event == "SessionEnd":
        return forward.session_completed_event(
            session_id=session_id, summary="Session ended", completion_kind="session",
            host=host)

    # Unknown / unsurfaced events (PreCompact, WorktreeCreate, …).
    return None


def seal_hook(
    forwarder: forward.FrameForwarder,
    agent_payload: dict[str, Any],
    *,
    session_id: str,
    request_id: str,
    host: str | None = None,
) -> bytes | None:
    """Map a hook delivery to a `ControlEvent` and seal it for the uplink.

    The daemon's send path: ``frame = seal_hook(...)``; ``uplink.enqueue(frame)``.
    Returns ``None`` for hook events that aren't surfaced (nothing to forward).
    """
    envelope = hook_to_event(
        agent_payload, session_id=session_id, request_id=request_id, host=host)
    if envelope is None:
        return None
    return forwarder.seal_event(envelope)


def directive_from_frame(
    forwarder: forward.FrameForwarder, frame: bytes
) -> dict[str, Any] | None:
    """Open an inbound frame and return the normalized directive body, or ``None``.

    The daemon's receive path: an `approval_resolved` frame from the Mac
    becomes the directive body the blocked hook's reply carries. Replays and
    non-decision frames return ``None`` (the hook then falls open).
    """
    envelope, is_duplicate = forwarder.open_event(frame)
    if is_duplicate:
        return None
    return directive_body_from_resolved(envelope.payload)


def directive_body_from_resolved(event_payload: dict[str, Any]) -> dict[str, Any] | None:
    """Map an ``approval_resolved`` event payload to a hook-reply directive body.

    Returns the normalized ``{"behavior": "allow"|"deny"}`` body the shim
    shapes into Claude's stdout, or ``None`` for outcomes that should fall
    through to the agent's own behaviour (``resolved_elsewhere``).

    ``allow_always`` ("don't ask again") additionally carries a session-scoped
    ``updatedPermissions`` ``setMode`` — the only documented no-reprompt
    mechanism (docs/spec/hooks.md §4.3 Pattern 3) — kept byte-identical to the
    Swift ``MacSessionMonitor.reply`` / ``HookDirective`` shape (Issue 3).
    """
    if event_payload.get("kind") != "approval_resolved":
        return None
    outcome = event_payload.get("outcome")
    if outcome == "allow_once":
        return {"behavior": "allow"}
    if outcome == "allow_always":
        return {
            "behavior": "allow",
            "updatedPermissions": [
                {"type": "setMode", "mode": "acceptEdits", "destination": "session"}
            ],
        }
    if outcome == "deny":
        body: dict[str, Any] = {"behavior": "deny"}
        summary = event_payload.get("summary")
        if isinstance(summary, str):
            body["reason"] = summary
        return body
    return None  # resolved_elsewhere / unknown → defer to the agent
