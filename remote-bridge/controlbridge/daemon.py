"""Edge-agent daemon (see docs/design/ssh-bridge.md §5.2).

Long-running process on the remote host. Responsibilities:

* Own the local Unix domain socket the hook shim talks to.
* Hold the persistent encrypted uplink to the Control Tower relay.
* Hold the per-remote site key (X25519 secret + Hub-issued bearer).
* Heartbeat, reconnect, demultiplex relay events into local sockets.

Phase 1 status: the *local* loopback half of §5.2 is wired up — the daemon
accepts connections, reads one request envelope, replies with a stub
directive, and closes. The offline crypto is now real: the X25519 / HKDF /
AES-256-GCM frame layer (``controlbridge.crypto``), the edge-side pairing
derivation + 0600 persistence (``controlbridge.pairing``), and the uplink
framing / RESUME / backoff (``controlbridge.uplink``) are implemented and
unit-tested. What remains a ``# PHASE-2:`` integration step is the *live*
network: the Hub claim/confirm POSTs and the websocket connect to the relay.
Those crypto modules are imported lazily (inside :func:`pair` / :func:`start`)
so a remote missing the ``cryptography`` wheel can still bind the local
loopback (local-first / fail-open).
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import threading
from pathlib import Path
from typing import Any, Callable

from controlbridge.envelope import (
    SCHEMA_VERSION,
    Envelope,
    EnvelopeKind,
    decode,
    default_host,
    encode,
)

# Reconnect / heartbeat budgets per ssh-bridge.md §5.5.
RECONNECT_INITIAL_S: float = 1.0
RECONNECT_MAX_S: float = 60.0
HEARTBEAT_INTERVAL_S: float = 30.0
HEARTBEAT_DEAD_AFTER_S: float = 90.0

# Phase-1 listen backlog. We only loopback locally so a small backlog is fine;
# the threaded accept loop drains it quickly.
LISTEN_BACKLOG: int = 16

# Per-connection budget for reading the hook's single request frame. Generous
# enough to tolerate slow stdin chunking on the hook side; short enough to
# free the worker thread if a client wedges.
READ_REQUEST_TIMEOUT_S: float = 5.0

# Relay BASE — scheme + host only. The actual uplink target is the per-Pairing
# room socket, composed at connect time as ``<base>/room/<room_id>/socket``
# (the real worker route in relay/src/worker.ts; the old ``/edge/v1`` had NO
# handler). See ssh-bridge.md §5.1 and controlbridge.uplink.room_socket_url.
DEFAULT_RELAY_URL = "wss://relay.control-tower.example"


# ---------------------------------------------------------------------------
# Filesystem layout (per ssh-bridge.md §5.2 / §5.3 — all per-user, no root).
# ---------------------------------------------------------------------------


def _edge_root() -> Path:
    return Path.home() / ".control-tower"


def _socket_path() -> Path:
    """Match the path the hook shim resolves."""
    override = os.environ.get("CONTROL_TOWER_EDGE_SOCKET")
    if override:
        return Path(override)
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    if xdg:
        return Path(xdg) / "control-tower-edge.sock"
    return _edge_root() / "edge.sock"


def _site_key_path() -> Path:
    return _edge_root() / "edge" / "keys" / "site.json"


def _ensure_layout() -> None:
    """Create the per-user state dir at 0700, idempotently."""
    root = _edge_root()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(root, 0o700)
    except OSError:
        # Permission denied on a pre-existing dir we don't own — keep going.
        pass


# ---------------------------------------------------------------------------
# Site-key loader (phase-1 stub).
# ---------------------------------------------------------------------------


def _load_site_key() -> dict[str, Any] | None:
    """Return the site-key blob written at pairing time, if present.

    PHASE-2: decrypt under the OS keyring on platforms that have one
    (libsecret, macOS Keychain). For phase 1 we just read the 0600 file
    and return its JSON contents.
    """
    path = _site_key_path()
    if not path.is_file():
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None


# ---------------------------------------------------------------------------
# Local Unix-socket server — phase-1 loopback for round-tripping hooks.
# ---------------------------------------------------------------------------


def _greeting_envelope() -> Envelope:
    return Envelope(
        kind=EnvelopeKind.GREETING,
        host=default_host(),
        payload={
            "schema_version": SCHEMA_VERSION,
            "server": "control-tower-edge",
            "capabilities": ["events", "approval-round-trip"],
        },
    )


def _stub_reply_for(request: Envelope) -> Envelope:
    """Phase-1 stub directive — see ssh-bridge.md §5.6 for the real shape."""
    agent_event = str(request.payload.get("agent_event") or "")
    if agent_event == "PermissionRequest":
        agent_payload: dict[str, Any] = {
            "hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": {"behavior": "allow"},
            },
        }
    else:
        agent_payload = {"directive": "noop", "reason": "phase-1-stub"}
    return Envelope(
        kind=EnvelopeKind.REPLY,
        host=default_host(),
        reply_to=request.id,
        payload={
            "kind": "directive",
            "agent": request.payload.get("agent", "claude_code"),
            "agent_payload": agent_payload,
        },
    )


def _read_one_frame(conn: socket.socket, timeout_s: float) -> bytes | None:
    """Read up to one NDJSON frame from ``conn`` within ``timeout_s``.

    Returns the line (without the trailing ``\\n``) on success, ``None``
    on EOF / error / timeout.
    """
    conn.settimeout(timeout_s)
    buf = bytearray()
    while b"\n" not in buf:
        try:
            chunk = conn.recv(4096)
        except (OSError, socket.timeout):
            return None
        if not chunk:
            return None
        buf.extend(chunk)
        # Defensive cap — phase-1 frames are tiny; refuse 1 MB+ of unframed input.
        if len(buf) > 1 << 20:
            return None
    line, _, _rest = bytes(buf).partition(b"\n")
    return line


def _serve_one(conn: socket.socket) -> None:
    """Handle a single hook connection: greet, read one envelope, reply, close.

    Resilient to the fire-and-forget case where the hook writes its
    request and closes before reading anything — we silently swallow the
    resulting ``BrokenPipeError`` rather than tearing down the listener.
    """
    try:
        try:
            conn.sendall(encode(_greeting_envelope()))
        except (BrokenPipeError, ConnectionResetError, OSError):
            return
        line = _read_one_frame(conn, READ_REQUEST_TIMEOUT_S)
        if line is None:
            return
        try:
            request = decode(line)
        except (ValueError, json.JSONDecodeError):
            return
        # Phase-1 envelope validation: only schema v1, only request frames.
        if request.v != SCHEMA_VERSION or request.kind != EnvelopeKind.REQUEST:
            return
        try:
            conn.sendall(encode(_stub_reply_for(request)))
        except (BrokenPipeError, ConnectionResetError, OSError):
            return
    finally:
        try:
            conn.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            conn.close()
        except OSError:
            pass


def _bind_local_socket(path: Path) -> socket.socket:
    """Bind the daemon's listening socket at 0600 in a 0700 parent dir."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.exists() or path.is_symlink():
        try:
            path.unlink()
        except OSError:
            pass
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.bind(str(path))
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    sock.listen(LISTEN_BACKLOG)
    return sock


def serve(
    sock_path: Path | None = None,
    *,
    stop_event: threading.Event | None = None,
    on_ready: Callable[[], None] | None = None,
) -> int:
    """Run the local loopback accept loop until ``stop_event`` is set.

    Each accepted connection is handed off to a daemon thread that runs
    :func:`_serve_one`. This keeps the accept loop responsive while a
    round-trip ``PermissionRequest`` hook is blocked waiting for its
    reply — without it a single in-flight approval would freeze every
    other hook on the box.

    Parameters
    ----------
    sock_path:
        Override for the listen socket path. Defaults to the standard
        resolution in :func:`_socket_path` so production calls do not
        need an explicit argument.
    stop_event:
        Cooperative shutdown signal. The accept loop polls it between
        accepts with a 100 ms wakeup so tests can stop the daemon
        cleanly.
    on_ready:
        Optional callback invoked exactly once after the listener is
        bound. Tests use it to unblock a fixture that started the
        daemon in a background thread.
    """
    path = sock_path if sock_path is not None else _socket_path()
    listener = _bind_local_socket(path)
    listener.settimeout(0.1)
    if on_ready is not None:
        try:
            on_ready()
        except Exception:  # noqa: BLE001 — readiness callback must not crash the loop.
            pass
    try:
        while stop_event is None or not stop_event.is_set():
            try:
                conn, _addr = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                if stop_event is not None and stop_event.is_set():
                    break
                continue
            t = threading.Thread(
                target=_serve_one,
                args=(conn,),
                name="control-tower-edge-conn",
                daemon=True,
            )
            t.start()
        return 0
    finally:
        try:
            listener.close()
        except OSError:
            pass
        try:
            path.unlink()
        except OSError:
            pass


def start() -> int:
    """Run the edge daemon.

    Phase 1: local-only loopback. PHASE-2: connect persistent WebSocket
    to the relay, run the send/receive loop, and demultiplex inbound
    replies into the local-socket clients keyed by ``reply_to``.
    Heartbeat every :data:`HEARTBEAT_INTERVAL_S`; declare dead at
    :data:`HEARTBEAT_DEAD_AFTER_S`; reconnect with jittered exponential
    backoff capped at :data:`RECONNECT_MAX_S`.
    """
    _ensure_layout()
    site_key = _load_site_key()
    if site_key is None:
        sys.stderr.write(
            "control-tower-edge: no site key at "
            f"{_site_key_path()}; run `control-tower-edge pair <code>` first.\n"
        )
        # Phase 1: we still bind the local socket so the hook shim can be
        # exercised in development. PHASE-2: bail out here when the relay
        # uplink is mandatory.

    relay_base = os.environ.get("CONTROL_TOWER_RELAY_URL", DEFAULT_RELAY_URL)
    record = None
    try:
        from controlbridge import pairing

        record = pairing.load_pairing()
    except ImportError:
        # The `cryptography` wheel is absent: the uplink/pairing cannot run,
        # but the local loopback MUST still bind (local-first / fail-open).
        # Fall through with no pairing record.
        sys.stderr.write(
            "control-tower-edge: cryptography not installed; uplink/pairing "
            "disabled, binding local loopback only.\n"
        )
    if record is not None:
        from controlbridge.forward import FrameForwarder
        from controlbridge.uplink import room_socket_url

        # The edge's seal/open engine for the Mac↔edge Pairing. The send path
        # is `controlbridge.hookmap.seal_hook(forwarder, …)` → `uplink.enqueue`;
        # the receive path is `hookmap.directive_from_frame(forwarder, frame)`.
        # Both are implemented + unit-tested; what remains PHASE-2 is bridging
        # the blocking local hook socket to the async uplink run loop.
        forwarder = FrameForwarder(record)
        target = room_socket_url(relay_base, record.room_id_raw.hex())
        sys.stderr.write(
            f"control-tower-edge: paired (role={record.role}); hook forwarding "
            f"ready via hookmap + FrameForwarder (seal dir "
            f"{forwarder.seal_direction.name}). Uplink target {target} not yet "
            "connected (PHASE-2 network step).\n"
        )
    else:
        sys.stderr.write(
            f"control-tower-edge: phase-1 stub; relay base {relay_base} not "
            "contacted (no pairing yet).\n"
        )
    sys.stderr.write(f"control-tower-edge: listening on {_socket_path()}\n")

    try:
        return serve()
    except KeyboardInterrupt:
        return 0


# ---------------------------------------------------------------------------
# Pairing — phase-2 scaffold only.
# ---------------------------------------------------------------------------


def _claim_from_hub(code: str, relay_base: str) -> dict[str, Any] | None:
    """Exchange the pairing code with the Hub for the Mac's pubkey + ids.

    The network half of the handshake (pairing.md §5.2 steps 3-8):

    1. POST ``<relay>/pair/claim`` with the 6-digit ``code`` and our freshly
       generated X25519 public key; receive the Mac's ``host_pubkey`` +
       ``room_id``.
    2. Derive ``K_pair`` and the fingerprint locally, surface the fingerprint
       for the operator to compare with the Mac's screen.
    3. POST ``<relay>/pair/confirm`` with ``{side:"companion", fp_hash}``;
       receive ``{pairing_id, token}`` once both fingerprints match.

    PHASE-2: this needs a deployed or ``wrangler dev`` relay to be reachable,
    so it is an integration item. Returning ``None`` here keeps :func:`pair`
    honest — it does not fabricate a pairing. The pure derivation+persistence
    that runs ON the result lives in :mod:`controlbridge.pairing` and is fully
    unit-tested without a network.
    """
    # PHASE-2: implement the two POSTs (claim + confirm) against ``relay_base``.
    # Once wired, return a dict with at least:
    #   {"peer_pubkey": <32 raw bytes>, "room_id": <str|bytes>,
    #    "pairing_id": <str>, "bearer_token": <str|None>}
    # and pair() will derive + persist via controlbridge.pairing.pair_with_peer.
    _ = (code, relay_base)
    return None


def pair(code: str) -> int:
    """Exchange the pairing code for a site key (ssh-bridge.md §5.4).

    Drives :mod:`controlbridge.pairing`: once the Hub returns the Mac's
    X25519 public key, the ``room_id`` and the ``pairing_id`` (via
    :func:`_claim_from_hub`), we derive ``K_pair`` and the fingerprint and
    persist ``{pairing_id, K_pair, peer_pubkey, room_id, role}`` to
    ``~/.control-tower/edge/keys/site.json`` at mode 0600.

    The network claim is PHASE-2 (needs a reachable relay); when it is not
    wired :func:`_claim_from_hub` returns ``None`` and we exit nonzero rather
    than fabricate a pairing. The derive+persist path itself is real.
    """
    _ensure_layout()
    try:
        from controlbridge import pairing
    except ImportError:
        sys.stderr.write(
            "control-tower-edge pair: the `cryptography` package is required "
            "to pair but is not installed; install the project with its "
            "dependencies first.\n"
        )
        return 1
    relay_base = os.environ.get("CONTROL_TOWER_RELAY_URL", DEFAULT_RELAY_URL)
    claim = _claim_from_hub(code, relay_base)
    if claim is None:
        sys.stderr.write(
            "control-tower-edge pair: Hub claim not reachable in this build "
            "(PHASE-2 network step); see docs/design/ssh-bridge.md §5.4 and "
            "docs/design/pairing.md §5.2.\n"
        )
        return 1

    try:
        peer_pubkey = claim["peer_pubkey"]
        if isinstance(peer_pubkey, str):
            peer_pubkey = bytes.fromhex(peer_pubkey)
        record = pairing.pair_with_peer(
            peer_pubkey=peer_pubkey,
            room_id=claim["room_id"],
            pairing_id=str(claim["pairing_id"]),
            expected_fingerprint=claim.get("expected_fingerprint"),
            bearer_token=claim.get("bearer_token"),
        )
    except (KeyError, ValueError, pairing.PairingError) as exc:
        sys.stderr.write(f"control-tower-edge pair: failed: {exc}\n")
        return 1

    sys.stdout.write(
        "control-tower-edge pair: paired. "
        f"pairing_id={record.pairing_id} fingerprint={record.fingerprint_hex()}\n"
    )
    sys.stdout.write(
        "control-tower-edge pair: compare the fingerprint above with the Mac "
        "screen before trusting this remote.\n"
    )
    return 0


# ---------------------------------------------------------------------------
# Status.
# ---------------------------------------------------------------------------


def status() -> int:
    """Print a short health summary for ``control-tower-edge status``."""
    site_key = _load_site_key()
    sock = _socket_path()
    sys.stdout.write(f"socket:   {sock} ({'present' if sock.exists() else 'absent'})\n")
    sys.stdout.write(f"site key: {'configured' if site_key else 'missing (run pair)'}\n")
    sys.stdout.write(
        f"relay:    {os.environ.get('CONTROL_TOWER_RELAY_URL', DEFAULT_RELAY_URL)}\n"
    )
    return 0


# ---------------------------------------------------------------------------
# CLI entry point.
# ---------------------------------------------------------------------------


def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="control-tower-edge",
        description="Control Tower remote-host edge agent.",
    )
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("start", help="Run the daemon (local loopback in phase 1).")
    pair_p = sub.add_parser("pair", help="Pair this remote with a Mac (phase 2).")
    pair_p.add_argument("code", help="One-time pairing code shown on the Mac.")
    sub.add_parser("status", help="Print a brief health summary.")
    return p


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    if args.cmd == "start":
        return start()
    if args.cmd == "pair":
        return pair(args.code)
    if args.cmd == "status":
        return status()
    return 2


if __name__ == "__main__":
    sys.exit(main())
