"""Fail-open invariant tests (ssh-bridge.md §3.1, §5.5).

Every failure mode the hook shim can see must produce:

* exit code 0,
* empty stdout (Claude reads stdout and tries to parse JSON; partial /
  non-JSON would break the agent),
* no exception escaping.

We exercise the entry point directly (``hook.main``) with stdin/stdout
redirected so the assertions live in-process — no subprocesses, no flaky
timing.
"""

from __future__ import annotations

import io
import json
import socket
import sys
import tempfile
import threading
import time
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import pytest

from controlbridge import hook


@pytest.fixture
def short_tmpdir() -> Iterator[Path]:
    """A short tmpdir under ``/tmp`` — macOS' default tmp path is too long for AF_UNIX."""
    with tempfile.TemporaryDirectory(prefix="ct-edge-", dir="/tmp") as d:
        yield Path(d)


@contextmanager
def _redirected(stdin_text: str) -> Iterator[io.StringIO]:
    """Replace ``sys.stdin``/``sys.stdout`` for the duration of the block.

    Yields the buffer that captured stdout.
    """
    old_in, old_out = sys.stdin, sys.stdout
    sys.stdin = io.StringIO(stdin_text)
    out = io.StringIO()
    sys.stdout = out
    try:
        yield out
    finally:
        sys.stdin = old_in
        sys.stdout = old_out


def _set_socket_env(monkeypatch: pytest.MonkeyPatch, path: Path) -> None:
    monkeypatch.setenv("CONTROL_TOWER_EDGE_SOCKET", str(path))
    monkeypatch.delenv("XDG_RUNTIME_DIR", raising=False)
    # Cap the approval timeout so tests cannot hang even if a budget bug regresses.
    monkeypatch.setenv("CONTROL_TOWER_APPROVAL_TIMEOUT", "2")


def test_socket_dir_missing_exits_zero_with_no_stdout(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    sock = short_tmpdir / "does-not-exist" / "edge.sock"
    _set_socket_env(monkeypatch, sock)
    payload = json.dumps({"hook_event_name": "PreToolUse", "session_id": "s"})
    with _redirected(payload) as out:
        rc = hook.main()
    assert rc == 0
    assert out.getvalue() == ""


def test_socket_file_exists_but_refused_exits_zero(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Touch a regular file at the socket path — connect() will fail with
    # ENOTSOCK / ECONNREFUSED depending on platform. Either way: fail open.
    sock = short_tmpdir / "edge.sock"
    sock.write_bytes(b"")
    _set_socket_env(monkeypatch, sock)
    payload = json.dumps({"hook_event_name": "PreToolUse", "session_id": "s"})
    with _redirected(payload) as out:
        rc = hook.main()
    assert rc == 0
    assert out.getvalue() == ""


def test_malformed_stdin_exits_zero(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    sock = short_tmpdir / "edge.sock"
    _set_socket_env(monkeypatch, sock)
    with _redirected("{not json at all") as out:
        rc = hook.main()
    assert rc == 0
    assert out.getvalue() == ""


def test_empty_stdin_does_not_crash(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    sock = short_tmpdir / "edge.sock"
    _set_socket_env(monkeypatch, sock)
    with _redirected("") as out:
        rc = hook.main()
    assert rc == 0
    assert out.getvalue() == ""


def test_round_trip_reply_malformed_exits_zero_silently(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A listener that replies with garbage must produce no stdout."""
    sock_path = short_tmpdir / "edge.sock"
    _set_socket_env(monkeypatch, sock_path)
    # Shorten the approval timeout so the hook can give up quickly when the
    # listener never sends a parseable reply.
    monkeypatch.setenv("CONTROL_TOWER_APPROVAL_TIMEOUT", "1")

    with _bad_listener(sock_path, response=b"not-a-json-line\n") as ready:
        ready.wait(timeout=2.0)
        payload = json.dumps(
            {"hook_event_name": "PermissionRequest", "session_id": "s"}
        )
        with _redirected(payload) as out:
            rc = hook.main()
        assert rc == 0
        assert out.getvalue() == ""


def test_fire_and_forget_listener_never_replies_exits_within_budget(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Fire-and-forget hooks must not block on the listener.

    The hook writes its envelope and closes; the listener never has to
    reply. We verify the hook returns promptly even when the listener is
    a black hole.
    """
    sock_path = short_tmpdir / "edge.sock"
    _set_socket_env(monkeypatch, sock_path)

    with _silent_listener(sock_path) as ready:
        ready.wait(timeout=2.0)
        payload = json.dumps({"hook_event_name": "PreToolUse", "session_id": "s"})
        start = time.monotonic()
        with _redirected(payload) as out:
            rc = hook.main()
        elapsed = time.monotonic() - start
        assert rc == 0
        assert out.getvalue() == ""
        # Hook should not block on a fire-and-forget event. Generous slack
        # for slow CI; the budget itself is 1 s.
        assert elapsed < 3.0, f"hook took {elapsed:.2f}s on fire-and-forget"


def test_main_does_not_propagate_systemexit(
    short_tmpdir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A SystemExit raised mid-flight (e.g. from a signal handler) is swallowed."""
    sock = short_tmpdir / "edge.sock"
    _set_socket_env(monkeypatch, sock)

    def _boom(_: Path) -> socket.socket:
        raise SystemExit(7)

    monkeypatch.setattr(hook, "_connect", _boom)
    payload = json.dumps({"hook_event_name": "PreToolUse", "session_id": "s"})
    with _redirected(payload) as out:
        rc = hook.main()
    assert rc == 0
    assert out.getvalue() == ""


# ---------------------------------------------------------------------------
# Minimal Unix-socket listeners used by the fail-open tests above.
# ---------------------------------------------------------------------------


@contextmanager
def _silent_listener(path: Path) -> Iterator[threading.Event]:
    """Accept one connection, send a greeting-shaped greeting, then sleep."""
    from controlbridge.envelope import Envelope, EnvelopeKind, encode

    ready = threading.Event()
    stop = threading.Event()

    def _serve() -> None:
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(path))
        listener.listen(1)
        listener.settimeout(0.1)
        ready.set()
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                conn.sendall(
                    encode(
                        Envelope(
                            kind=EnvelopeKind.GREETING,
                            host="test",
                            payload={"server": "test"},
                        )
                    )
                )
            except OSError:
                pass
            # Read whatever the hook sends, then ignore it.
            conn.settimeout(2.0)
            try:
                conn.recv(65536)
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
        try:
            listener.close()
        except OSError:
            pass

    t = threading.Thread(target=_serve, name="silent-listener", daemon=True)
    t.start()
    try:
        yield ready
    finally:
        stop.set()
        t.join(timeout=2.0)
        try:
            path.unlink()
        except OSError:
            pass


@contextmanager
def _bad_listener(path: Path, response: bytes) -> Iterator[threading.Event]:
    """Send ``response`` (a malformed frame) in place of a valid reply."""
    ready = threading.Event()
    stop = threading.Event()

    def _serve() -> None:
        from controlbridge.envelope import Envelope, EnvelopeKind, encode

        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(path))
        listener.listen(1)
        listener.settimeout(0.1)
        ready.set()
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                conn.sendall(
                    encode(
                        Envelope(
                            kind=EnvelopeKind.GREETING,
                            host="test",
                            payload={"server": "test"},
                        )
                    )
                )
                conn.settimeout(2.0)
                try:
                    conn.recv(65536)
                except OSError:
                    pass
                conn.sendall(response)
            except OSError:
                pass
            try:
                conn.close()
            except OSError:
                pass
        try:
            listener.close()
        except OSError:
            pass

    t = threading.Thread(target=_serve, name="bad-listener", daemon=True)
    t.start()
    try:
        yield ready
    finally:
        stop.set()
        t.join(timeout=2.0)
        try:
            path.unlink()
        except OSError:
            pass
