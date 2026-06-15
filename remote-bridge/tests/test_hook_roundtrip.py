"""End-to-end loopback: hook shim ↔ edge daemon (ssh-bridge.md §5.6).

Drives the real daemon (in a background thread) and the real hook
function (in-process) over a real Unix domain socket. Verifies:

* ``PermissionRequest`` → directive JSON appears on stdout shaped like
  Claude pattern 3 (docs/spec/hooks.md §4.3).
* ``PreToolUse`` (fire-and-forget) → stdout empty, no block.

Threading rather than asyncio: the daemon's accept loop is synchronous,
and the loopback is a single connection — a daemon thread is the
simpler harness. The daemon exposes a cooperative ``stop_event`` so
tests don't leak resources.
"""

from __future__ import annotations

import io
import json
import sys
import tempfile
import threading
import time
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import pytest

from controlbridge import daemon, hook


@pytest.fixture
def short_tmpdir() -> Iterator[Path]:
    """A short tmpdir under ``/tmp`` — macOS' default tmp path is too long for AF_UNIX."""
    with tempfile.TemporaryDirectory(prefix="ct-edge-", dir="/tmp") as d:
        yield Path(d)


@contextmanager
def _running_daemon(sock_path: Path) -> Iterator[Path]:
    """Start the daemon's local-socket loop in a thread; tear down on exit."""
    ready = threading.Event()
    stop = threading.Event()

    def _run() -> None:
        daemon.serve(sock_path=sock_path, stop_event=stop, on_ready=ready.set)

    t = threading.Thread(target=_run, name="edge-daemon", daemon=True)
    t.start()
    if not ready.wait(timeout=2.0):
        stop.set()
        t.join(timeout=1.0)
        raise RuntimeError("edge daemon failed to start within 2s")
    try:
        yield sock_path
    finally:
        stop.set()
        t.join(timeout=2.0)


@contextmanager
def _redirected(stdin_text: str) -> Iterator[io.StringIO]:
    old_in, old_out = sys.stdin, sys.stdout
    sys.stdin = io.StringIO(stdin_text)
    out = io.StringIO()
    sys.stdout = out
    try:
        yield out
    finally:
        sys.stdin = old_in
        sys.stdout = old_out


def _prep_env(monkeypatch: pytest.MonkeyPatch, sock: Path) -> None:
    monkeypatch.setenv("CONTROL_TOWER_EDGE_SOCKET", str(sock))
    monkeypatch.delenv("XDG_RUNTIME_DIR", raising=False)
    monkeypatch.setenv("CONTROL_TOWER_APPROVAL_TIMEOUT", "5")


def test_permission_request_round_trip_emits_claude_directive(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    sock = short_tmpdir / "edge.sock"
    _prep_env(monkeypatch, sock)
    with _running_daemon(sock):
        payload = json.dumps(
            {
                "session_id": "abc-123",
                "transcript_path": "/tmp/x.jsonl",
                "cwd": "/tmp",
                "hook_event_name": "PermissionRequest",
                "tool_name": "Bash",
                "tool_input": {"command": "ls"},
            }
        )
        with _redirected(payload) as out:
            rc = hook.main()

    assert rc == 0
    raw = out.getvalue()
    assert raw, "hook should emit a directive on the success path"
    directive = json.loads(raw)
    # Claude pattern 3 (docs/spec/hooks.md §4.3).
    assert "hookSpecificOutput" in directive
    inner = directive["hookSpecificOutput"]
    assert inner["hookEventName"] == "PermissionRequest"
    assert inner["decision"]["behavior"] in ("allow", "deny")


def test_pre_tool_use_fire_and_forget_emits_no_directive(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    sock = short_tmpdir / "edge.sock"
    _prep_env(monkeypatch, sock)
    with _running_daemon(sock):
        payload = json.dumps(
            {
                "session_id": "abc-123",
                "hook_event_name": "PreToolUse",
                "tool_name": "Bash",
                "tool_input": {"command": "ls"},
            }
        )
        start = time.monotonic()
        with _redirected(payload) as out:
            rc = hook.main()
        elapsed = time.monotonic() - start

    assert rc == 0
    assert out.getvalue() == ""
    assert elapsed < 3.0


def test_concurrent_hooks_do_not_block_each_other(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The daemon must handle a second hook while another's reply is pending."""
    sock = short_tmpdir / "edge.sock"
    _prep_env(monkeypatch, sock)

    results: dict[str, str] = {}

    def _drive(name: str, event: str) -> None:
        stdin = io.StringIO(
            json.dumps(
                {"session_id": name, "hook_event_name": event, "tool_name": "Bash"}
            )
        )
        stdout = io.StringIO()
        hook.main(stdin=stdin, stdout=stdout)
        results[name] = stdout.getvalue()

    with _running_daemon(sock):
        threads = [
            threading.Thread(target=_drive, args=("a", "PermissionRequest"), daemon=True),
            threading.Thread(target=_drive, args=("b", "PreToolUse"), daemon=True),
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=5.0)
            assert not t.is_alive(), "hook thread did not exit within budget"

    assert results["a"], "PermissionRequest must produce a directive"
    assert results["b"] == "", "PreToolUse must stay silent"
