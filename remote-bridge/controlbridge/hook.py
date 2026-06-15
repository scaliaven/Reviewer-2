"""Per-event hook shim (see docs/design/ssh-bridge.md §5.2 and §5.6).

Invoked by Claude Code (or another agent) for every hook event. Reads the
agent's JSON payload on stdin, wraps it in an envelope, dispatches it to
the local edge-agent Unix socket, and either exits immediately
(fire-and-forget) or blocks for a directive (round-trip approval flow).

Hard invariants:

* **Never raise to the agent.** The entire :func:`main` body is wrapped
  in a catch-all that exits ``0`` with no stdout on any failure path.
  This is the fail-open contract from ssh-bridge.md §3.1 / §5.5: "if the
  bridge listener is gone, the network is gone, the relay is gone, or
  the user's Mac is asleep, the worst outcome is that the user does not
  see the session — not that Claude Code hangs."
* **Local I/O only.** The hook never talks to the relay directly. The
  edge agent owns the uplink and the site key (ssh-bridge.md §5.2).
* **Budgets per ssh-bridge.md §5.5.** 200 ms connect, 1 s write for
  every event; long block (configurable, default 24 h) for
  ``PermissionRequest`` round-trips.
* **stdout discipline.** Claude reads stdout and tries to parse JSON
  from it (docs/spec/hooks.md §4). The only thing this shim writes to
  stdout is the success-path directive — never an error, never a partial
  frame, never a stack trace.
"""

from __future__ import annotations

import json
import os
import socket
import sys
import time
from pathlib import Path
from typing import IO, Any

from controlbridge.envelope import (
    Envelope,
    EnvelopeKind,
    decode,
    default_host,
    encode,
)

# Budgets — keep in lockstep with ssh-bridge.md §5.5.
CONNECT_TIMEOUT_S: float = 0.2
WRITE_TIMEOUT_S: float = 1.0
FIRE_AND_FORGET_DEADLINE_S: float = 1.0
DEFAULT_APPROVAL_TIMEOUT_S: int = 24 * 60 * 60

# Hook event names the agent layer asks us to round-trip. Tight allowlist —
# anything not listed here defaults to fire-and-forget, so future Anthropic
# hook additions cannot accidentally start blocking the agent. ssh-bridge.md
# §5.6 and protocol.md §5.7 split the framing along exactly this line.
ROUND_TRIP_EVENTS: frozenset[str] = frozenset({"PermissionRequest"})


# ---------------------------------------------------------------------------
# Socket / env resolution.
# ---------------------------------------------------------------------------


def _socket_path() -> Path:
    """Resolve the edge-agent local socket path.

    Override via ``CONTROL_TOWER_EDGE_SOCKET`` env var. Default per
    ssh-bridge.md §5.2: ``$XDG_RUNTIME_DIR/control-tower-edge.sock`` if set,
    else ``~/.control-tower/edge.sock``.
    """
    override = os.environ.get("CONTROL_TOWER_EDGE_SOCKET")
    if override:
        return Path(override)
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    if xdg:
        return Path(xdg) / "control-tower-edge.sock"
    return Path.home() / ".control-tower" / "edge.sock"


def _approval_timeout_s() -> int:
    """Resolve the round-trip wait budget. Overridable via env."""
    raw = os.environ.get("CONTROL_TOWER_APPROVAL_TIMEOUT")
    if not raw:
        return DEFAULT_APPROVAL_TIMEOUT_S
    try:
        v = int(raw)
    except ValueError:
        return DEFAULT_APPROVAL_TIMEOUT_S
    return v if v > 0 else DEFAULT_APPROVAL_TIMEOUT_S


def _enrichment() -> dict[str, Any]:
    """Best-effort environment-derived context (ssh-bridge.md §3.4 / §5.7).

    Cheap, runs out of process, captures TTY/terminal hints that would be
    hard to reconstruct on the Mac side. Every read is guarded — if we
    cannot determine a field we drop it silently.
    """
    out: dict[str, Any] = {}
    # PHASE-2: expand to include git branch, container metadata, workspace
    # root inference, and a stable per-process session correlation token.
    for env_key in ("CLAUDE_PROJECT_DIR", "TERM_PROGRAM", "TERM", "SSH_CONNECTION"):
        val = os.environ.get(env_key)
        if val:
            out[env_key.lower()] = val
    try:
        out["tty"] = os.ttyname(0)
    except OSError:
        # Not a TTY (the usual case when launched by an agent runner).
        pass
    out["host"] = default_host()
    return out


# ---------------------------------------------------------------------------
# Payload parsing & envelope construction.
# ---------------------------------------------------------------------------


def _read_agent_payload(stream: IO[str]) -> dict[str, Any]:
    """Read the agent's hook payload from a text stream as a JSON object."""
    raw = stream.read()
    if not raw.strip():
        return {}
    obj = json.loads(raw)
    if not isinstance(obj, dict):
        raise ValueError("agent hook payload must be a JSON object")
    return obj


def _build_request(agent_payload: dict[str, Any]) -> tuple[Envelope, bool]:
    """Build the request envelope plus a flag indicating whether to block."""
    agent_event = str(agent_payload.get("hook_event_name") or "")
    expects_reply = agent_event in ROUND_TRIP_EVENTS

    # Derive the protocol.md §5.6 composite session id
    # (``<host>:<agent>:<agent_local_id>``). Claude Code sends a *bare*
    # agent-local id (a UUID); the Mac's ``SessionIdentity`` decoder REQUIRES
    # the composite form (`Sources/ControlCore/SessionIdentity.swift`) or it
    # drops the frame, so we construct it here rather than forwarding the bare
    # id. Hostnames never contain ``:`` so the two-separator split is safe.
    local_id = str(
        agent_payload.get("session_id")
        or agent_payload.get("transcript_path")
        or "unknown-session"
    )
    session_id = f"{default_host()}:claude_code:{local_id}"

    deadline_ms = (
        _approval_timeout_s() * 1000
        if expects_reply
        else int(FIRE_AND_FORGET_DEADLINE_S * 1000)
    )

    request_payload: dict[str, Any] = {
        "kind": "deliver_hook",
        "agent": "claude_code",
        "agent_event": agent_event,
        "session_id": session_id,
        "expects_reply": expects_reply,
        "deadline_ms": deadline_ms,
        "agent_payload": {
            **agent_payload,
            "enrichment": _enrichment(),
        },
    }
    env = Envelope(
        kind=EnvelopeKind.REQUEST,
        host=default_host(),
        payload=request_payload,
    )
    return env, expects_reply


# ---------------------------------------------------------------------------
# Socket I/O. Each phase gets its own explicit timeout (ssh-bridge.md §5.5).
# ---------------------------------------------------------------------------


def _connect(path: Path) -> socket.socket:
    """Open the local Unix socket within the connect budget."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(CONNECT_TIMEOUT_S)
    sock.connect(str(path))
    return sock


def _send(sock: socket.socket, env: Envelope) -> None:
    """Write the request envelope under the write-phase budget."""
    sock.settimeout(WRITE_TIMEOUT_S)
    sock.sendall(encode(env))


def _read_reply(
    sock: socket.socket,
    request_id: str,
    deadline_s: float,
) -> Envelope | None:
    """Block until a matching ``reply`` envelope arrives or the wall-clock deadline elapses.

    The deadline is enforced against ``time.monotonic`` rather than as a
    per-``recv`` socket timeout — partial frames must not extend the total
    wait beyond ``deadline_s``.
    """
    deadline = time.monotonic() + deadline_s
    buf = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        sock.settimeout(remaining)
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return None
        if not chunk:
            return None
        buf.extend(chunk)
        while b"\n" in buf:
            line, _, rest = bytes(buf).partition(b"\n")
            buf = bytearray(rest)
            if not line.strip():
                continue
            try:
                env = decode(line)
            except (ValueError, json.JSONDecodeError):
                # Malformed frame on the wire — keep reading; if nothing
                # valid arrives before the deadline we will fail open.
                continue
            if env.kind == EnvelopeKind.REPLY and env.reply_to == request_id:
                return env
            # Unrelated greeting / event / mismatched reply — keep reading.


# ---------------------------------------------------------------------------
# Directive shaping. Claude Code expects a specific stdout JSON shape per
# docs/spec/hooks.md §4.3 (pattern 3 for PermissionRequest).
# ---------------------------------------------------------------------------


def _shape_directive(agent_event: str, reply_payload: dict[str, Any]) -> dict[str, Any] | None:
    """Render the daemon's reply into the agent's expected stdout shape.

    For ``PermissionRequest`` we follow Claude pattern 3:

    .. code-block:: json

        {
          "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": {"behavior": "allow"|"deny", "updatedInput": {...}}
          }
        }

    The daemon's reply ``agent_payload`` is expected to carry either a
    pre-shaped ``hookSpecificOutput`` (forwarded verbatim) or the
    minimal ``{"behavior": ..., "updatedInput": ...}`` decision body,
    which we wrap. Anything else is treated as "no directive" — we drop
    it on the floor and the agent proceeds as if no hook ran.
    """
    body = reply_payload.get("agent_payload")
    if not isinstance(body, dict):
        return None

    # Daemon sent us the full Claude-shaped wrapper already — forward verbatim.
    if "hookSpecificOutput" in body or "continue" in body or "decision" in body:
        # Drop the wrapper if its hookEventName disagrees with the inbound
        # event — that would confuse the agent. Otherwise pass through.
        wrapper = body.get("hookSpecificOutput")
        if isinstance(wrapper, dict):
            named = wrapper.get("hookEventName")
            if named is not None and named != agent_event:
                return None
        return body

    if agent_event == "PermissionRequest":
        decision = body.get("decision")
        if isinstance(decision, dict) and decision.get("behavior") in ("allow", "deny"):
            return {
                "hookSpecificOutput": {
                    "hookEventName": "PermissionRequest",
                    "decision": decision,
                }
            }
        behavior = body.get("behavior")
        if behavior in ("allow", "deny"):
            decision_body: dict[str, Any] = {"behavior": behavior}
            if "updatedInput" in body:
                decision_body["updatedInput"] = body["updatedInput"]
            if "updatedPermissions" in body:
                decision_body["updatedPermissions"] = body["updatedPermissions"]
            return {
                "hookSpecificOutput": {
                    "hookEventName": "PermissionRequest",
                    "decision": decision_body,
                }
            }
        # Phase-1 stub directive — no usable decision body. Fail open.
        return None

    # Other round-trip events not yet implemented. Drop silently.
    return None


def _emit_directive(directive: dict[str, Any], stream: IO[str]) -> None:
    """Write a single JSON object to the given stream. Success path only."""
    stream.write(json.dumps(directive))
    stream.flush()


# ---------------------------------------------------------------------------
# Entry point.
# ---------------------------------------------------------------------------


def main(
    stdin: IO[str] | None = None,
    stdout: IO[str] | None = None,
) -> int:
    """Entry point — fail-open under all conditions (ssh-bridge.md §3.1).

    ``stdin`` and ``stdout`` default to ``sys.stdin`` / ``sys.stdout`` for the
    real CLI; tests inject ``io.StringIO`` so concurrent invocations do not
    fight over the process-wide stdio handles.

    Returns ``0`` whether the round-trip succeeded, the listener was
    absent, the reply was malformed, or the budget elapsed. The agent
    continues unaffected in every case.
    """
    in_stream = stdin if stdin is not None else sys.stdin
    out_stream = stdout if stdout is not None else sys.stdout
    try:
        agent_payload = _read_agent_payload(in_stream)
        agent_event = str(agent_payload.get("hook_event_name") or "")
        env, expects_reply = _build_request(agent_payload)
        with _connect(_socket_path()) as sock:
            _send(sock, env)
            if expects_reply:
                reply = _read_reply(sock, env.id, _approval_timeout_s())
                if reply is not None:
                    directive = _shape_directive(agent_event, reply.payload)
                    if directive is not None:
                        _emit_directive(directive, out_stream)
    except BaseException:  # noqa: BLE001 — fail-open invariant (ssh-bridge.md §3.1).
        # Hard fail-open: never raise to the agent, never write garbage to stdout.
        # We intentionally catch BaseException so KeyboardInterrupt / SystemExit
        # raised by underlying I/O during agent teardown still produce a clean exit.
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
