"""Unit tests for the edge hook→ControlEvent mapper (hookmap.py).

Mirrors the Swift ``HookEventMapperTests`` so both runtimes translate Claude
hooks into the same ControlEvent vocabulary.
"""

from __future__ import annotations

from controlbridge import hookmap

SESSION = "remote-host:claude_code:r1"


def test_session_start_becomes_running_session():
    env = hookmap.hook_to_event(
        {"hook_event_name": "SessionStart", "source": "startup"},
        session_id=SESSION, request_id="r1")
    assert env is not None
    assert env.payload["kind"] == "session_started"
    assert env.payload["session_id"] == SESSION
    assert env.payload["initial_stage"] == "running"
    assert env.payload["title"] == "r1"


def test_permission_request_becomes_approval_bound_to_request_id():
    env = hookmap.hook_to_event(
        {
            "hook_event_name": "PermissionRequest",
            "tool_name": "Bash",
            "tool_input": {"command": "rm -rf build/"},
        },
        session_id=SESSION, request_id="env-42")
    assert env.payload["kind"] == "approval_requested"
    assert env.payload["approval_id"] == "env-42"
    assert env.payload["prompt"]["title"] == "Run Bash"
    assert env.payload["prompt"]["summary"] == "`rm -rf build/`"
    assert "affected_path" not in env.payload["prompt"]


def test_file_tool_carries_affected_path():
    env = hookmap.hook_to_event(
        {
            "hook_event_name": "PreToolUse",
            "tool_name": "Edit",
            "tool_input": {"file_path": "/repo/App.swift"},
        },
        session_id=SESSION, request_id="r")
    assert env.payload["prompt"]["affected_path"] == "/repo/App.swift"
    assert env.payload["prompt"]["summary"] == "Edit /repo/App.swift"


def test_post_tool_use_is_activity():
    env = hookmap.hook_to_event(
        {"hook_event_name": "PostToolUse", "tool_name": "Bash"},
        session_id=SESSION, request_id="r")
    assert env.payload["kind"] == "activity_progressed"
    assert env.payload["summary"] == "Bash finished"


def test_stop_and_session_end_complete():
    stop = hookmap.hook_to_event(
        {"hook_event_name": "Stop"}, session_id=SESSION, request_id="r")
    assert stop.payload["kind"] == "session_completed"
    assert stop.payload["completion_kind"] == "turn"
    end = hookmap.hook_to_event(
        {"hook_event_name": "SessionEnd"}, session_id=SESSION, request_id="r")
    assert end.payload["completion_kind"] == "session"


def test_unknown_event_maps_to_none():
    assert hookmap.hook_to_event(
        {"hook_event_name": "PreCompact"}, session_id=SESSION, request_id="r") is None


def test_only_permission_request_expects_reply():
    assert hookmap.expects_reply("PermissionRequest")
    assert not hookmap.expects_reply("PreToolUse")
    assert not hookmap.expects_reply("Stop")


def test_directive_body_from_resolved():
    assert hookmap.directive_body_from_resolved(
        {"kind": "approval_resolved", "outcome": "allow_once"}) == {"behavior": "allow"}
    # allow_always ("don't ask again") carries the session-scoped setMode —
    # byte-identical to the Swift reply shape (Issue 3).
    assert hookmap.directive_body_from_resolved(
        {"kind": "approval_resolved", "outcome": "allow_always"}) == {
            "behavior": "allow",
            "updatedPermissions": [
                {"type": "setMode", "mode": "acceptEdits", "destination": "session"}
            ],
        }
    assert hookmap.directive_body_from_resolved(
        {"kind": "approval_resolved", "outcome": "deny", "summary": "blocked"}
    ) == {"behavior": "deny", "reason": "blocked"}
    assert hookmap.directive_body_from_resolved(
        {"kind": "approval_resolved", "outcome": "resolved_elsewhere"}) is None
    assert hookmap.directive_body_from_resolved({"kind": "activity_progressed"}) is None


def test_session_title_prefers_renamed_title_then_cwd_then_id():
    # session_title (the renamed name) wins, and the summary names the project.
    named = hookmap.hook_to_event(
        {
            "hook_event_name": "SessionStart",
            "session_title": "Ship the relay",
            "cwd": "/Users/alex/code/control-tower",
        },
        session_id=SESSION, request_id="r1")
    assert named.payload["title"] == "Ship the relay"
    assert named.payload["summary"] == "started in control-tower"

    # No title → the cwd basename (project folder), not the raw id.
    project = hookmap.hook_to_event(
        {"hook_event_name": "SessionStart", "cwd": "/Users/alex/code/control-tower"},
        session_id=SESSION, request_id="r1")
    assert project.payload["title"] == "control-tower"

    # No title, no cwd → the raw agent-local id is an acceptable last resort.
    bare = hookmap.hook_to_event(
        {"hook_event_name": "SessionStart", "source": "startup"},
        session_id=SESSION, request_id="r1")
    assert bare.payload["title"] == "r1"
    assert bare.payload["summary"] == "started (startup)"


def test_approval_body_renders_bash_and_edit():
    bash = hookmap.hook_to_event(
        {
            "hook_event_name": "PermissionRequest",
            "tool_name": "Bash",
            "tool_input": {
                "command": "git add -A\ngit commit -m wip",
                "description": "Commit work",
            },
        },
        session_id=SESSION, request_id="r")
    assert bash.payload["prompt"]["body"] == "# Commit work\ngit add -A\ngit commit -m wip"

    edit = hookmap.hook_to_event(
        {
            "hook_event_name": "PreToolUse",
            "tool_name": "Edit",
            "tool_input": {
                "file_path": "/repo/App.swift",
                "old_string": "let x = 1",
                "new_string": "let x = 2",
            },
        },
        session_id=SESSION, request_id="r")
    assert edit.payload["prompt"]["body"] == "/repo/App.swift\n- let x = 1\n+ let x = 2"


def test_approval_body_absent_when_input_has_no_renderable_shape():
    env = hookmap.hook_to_event(
        {
            "hook_event_name": "PermissionRequest",
            "tool_name": "SomeTool",
            "tool_input": {"opaque": 7},
        },
        session_id=SESSION, request_id="r")
    assert "body" not in env.payload["prompt"]
