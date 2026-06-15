"""Unit tests for ``hook._build_request`` — the request-envelope builder.

The session id is the load-bearing detail: the Mac's ``SessionIdentity``
decoder (``Sources/ControlCore/SessionIdentity.swift``) only accepts the
``<host>:<agent>:<agent_local_id>`` composite. Claude Code delivers a *bare*
agent-local id, so the shim must construct the composite or the Mac silently
drops the frame. These tests pin that behaviour (protocol.md §5.6).
"""

from __future__ import annotations

from controlbridge import hook
from controlbridge.envelope import EnvelopeKind, default_host


def test_build_request_constructs_composite_session_id() -> None:
    env, expects_reply = hook._build_request(
        {"hook_event_name": "PreToolUse", "session_id": "abc-123", "tool_name": "Bash"}
    )

    assert env.kind == EnvelopeKind.REQUEST
    assert env.payload["session_id"] == f"{default_host()}:claude_code:abc-123"
    # Exactly three colon-separated segments, agent in the middle — the shape
    # SessionIdentity(_:) parses (split on ':' with maxSplits == 2).
    host, agent, local = env.payload["session_id"].split(":", 2)
    assert host == default_host()
    assert agent == "claude_code"
    assert local == "abc-123"
    assert expects_reply is False


def test_build_request_falls_back_to_transcript_then_placeholder() -> None:
    # No session_id -> transcript_path becomes the local id.
    env, _ = hook._build_request(
        {"hook_event_name": "SessionStart", "transcript_path": "/tmp/t.jsonl"}
    )
    assert env.payload["session_id"] == f"{default_host()}:claude_code:/tmp/t.jsonl"

    # Neither present -> a non-empty placeholder local id (never an empty
    # segment, which SessionIdentity would reject).
    env2, _ = hook._build_request({"hook_event_name": "SessionStart"})
    assert env2.payload["session_id"] == f"{default_host()}:claude_code:unknown-session"


def test_build_request_flags_permission_request_for_reply() -> None:
    _, expects_reply = hook._build_request(
        {"hook_event_name": "PermissionRequest", "session_id": "s"}
    )
    assert expects_reply is True
