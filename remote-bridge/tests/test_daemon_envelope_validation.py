"""Daemon-side envelope validation tests.

The daemon's local-socket loop must refuse envelopes that disagree with
the schema version, carry the wrong ``kind``, or omit required fields.
For anything malformed, the daemon drops the connection without sending
a reply — fail-open from the hook's perspective (no directive, agent
proceeds unchanged).
"""

from __future__ import annotations

import json
import socket
import tempfile
import threading
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import pytest

from controlbridge import daemon
from controlbridge.envelope import Envelope, EnvelopeKind, decode, encode


@pytest.fixture
def short_tmpdir() -> Iterator[Path]:
    """A short tmpdir under ``/tmp`` — macOS' default tmp path is too long for AF_UNIX."""
    with tempfile.TemporaryDirectory(prefix="ct-edge-", dir="/tmp") as d:
        yield Path(d)


@contextmanager
def _running_daemon(sock_path: Path) -> Iterator[Path]:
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


def _dial(path: Path, timeout: float = 1.0) -> socket.socket:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(str(path))
    return s


def _drain_one_line(sock: socket.socket, deadline_s: float = 1.0) -> bytes | None:
    sock.settimeout(deadline_s)
    buf = bytearray()
    while b"\n" not in buf:
        try:
            chunk = sock.recv(4096)
        except (OSError, socket.timeout):
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf).partition(b"\n")[0]


def test_daemon_sends_greeting_on_connect(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            line = _drain_one_line(conn)
            assert line is not None
            env = decode(line)
            assert env.kind == EnvelopeKind.GREETING
            assert env.payload.get("server") == "control-tower-edge"


def test_daemon_replies_to_valid_request(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            # Drain greeting first.
            _ = _drain_one_line(conn)
            req = Envelope(
                kind=EnvelopeKind.REQUEST,
                host="test",
                payload={
                    "kind": "deliver_hook",
                    "agent": "claude_code",
                    "agent_event": "PermissionRequest",
                    "session_id": "s",
                    "expects_reply": True,
                    "deadline_ms": 5000,
                    "agent_payload": {},
                },
            )
            conn.sendall(encode(req))
            line = _drain_one_line(conn, deadline_s=2.0)
            assert line is not None
            reply = decode(line)
            assert reply.kind == EnvelopeKind.REPLY
            assert reply.reply_to == req.id


def test_daemon_drops_wrong_version(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            _ = _drain_one_line(conn)
            # Hand-built envelope at v=2 — must be refused (no reply).
            raw = json.dumps(
                {
                    "v": 2,
                    "kind": "request",
                    "id": "01HZX5RZK53SP9SK20J3XZ7H6S",
                    "ts": "2026-05-31T18:42:02.310Z",
                    "host": "test",
                    "request": {"kind": "deliver_hook"},
                }
            ).encode("utf-8") + b"\n"
            conn.sendall(raw)
            # The daemon should close the connection; recv returns nothing.
            line = _drain_one_line(conn, deadline_s=1.0)
            assert line is None


def test_daemon_drops_wrong_kind(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            _ = _drain_one_line(conn)
            # Send a `reply` envelope where the daemon expects `request`.
            env = Envelope(
                kind=EnvelopeKind.REPLY,
                host="test",
                reply_to="something",
                payload={"kind": "directive"},
            )
            conn.sendall(encode(env))
            line = _drain_one_line(conn, deadline_s=1.0)
            assert line is None


def test_daemon_drops_missing_required_fields(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            _ = _drain_one_line(conn)
            raw = json.dumps({"v": 1, "kind": "request"}).encode("utf-8") + b"\n"
            conn.sendall(raw)
            line = _drain_one_line(conn, deadline_s=1.0)
            assert line is None


def test_daemon_drops_malformed_json(short_tmpdir: Path) -> None:
    sock_path = short_tmpdir / "edge.sock"
    with _running_daemon(sock_path):
        with _dial(sock_path) as conn:
            _ = _drain_one_line(conn)
            conn.sendall(b"{not json\n")
            line = _drain_one_line(conn, deadline_s=1.0)
            assert line is None


def test_pair_command_is_phase2_stub() -> None:
    """Pairing is not implemented yet; calling it returns nonzero."""
    rc = daemon.pair("ignored")
    assert rc != 0


@pytest.mark.parametrize(
    "argv,expected",
    [
        (["status"], 0),
        (["pair", "code123"], 1),
    ],
)
def test_cli_dispatch(argv: list[str], expected: int, monkeypatch: pytest.MonkeyPatch) -> None:
    # Redirect status output away from the test runner's captured streams.
    rc = daemon.main(argv)
    assert rc == expected
