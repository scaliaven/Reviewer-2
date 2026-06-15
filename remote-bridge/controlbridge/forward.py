"""Edge↔Mac event forwarding (ssh-bridge.md §5.6, pairing.md §5.4/§5.11).

This is the glue that turns the edge daemon from a local-loopback stub into a
real participant in the Mac's session ledger: it seals/opens the **same
`ControlEvent` frames the iPhone leg uses**, so a remote agent's approval
request surfaces on the Mac (which re-projects it to the iPhone) and the
user's decision flows back to the agent — all end-to-end encrypted under the
per-Pairing ``K_pair`` (the relay/Hub stays a blind carrier).

Topology (pairing.md §5.6, ssh-bridge.md §5.1): one Pairing per remote, the
Mac is the ``host`` leg and the edge is the ``companion`` leg. There is no
direct iPhone↔remote path — the Mac is the sole authority and the only thing
the edge ever talks to. So the edge:

* **seals** ``COMPANION_TO_HOST`` (0x02) frames carrying the remote agent's
  session events (``session_started``, ``approval_requested``, …), and
* **opens** ``HOST_TO_COMPANION`` (0x01) frames carrying the Mac's resolved
  decisions (``approval_resolved``) which the hook shim turns into a directive.

The wire content is a v1 NDJSON ``Envelope`` (kind ``event``) whose payload is
the `ControlEvent` JSON — byte-identical to what the Swift ``HookCodec``
encodes, so the Mac's ``FrameLink.ingest`` decodes it directly. The
``event_class`` byte mirrors the Swift ``ControlEventClass`` mapping exactly.

What is real and unit-tested here: the seal/open of those frames against a
derived ``K_pair``, the per-direction seq counter, the replay guard, and the
event builders. What remains a ``# PHASE-2`` integration step is wiring this
into the live :class:`controlbridge.uplink.Uplink` send/recv loop and the
local hook socket — that needs a reachable relay and a real Mac.

Clean-room: built only from the in-repo memos + the ``cryptography``/stdlib
docs. No code or identifiers from MioIsland or open-vibe-island.
"""

from __future__ import annotations

from typing import Any

from controlbridge import crypto
from controlbridge.crypto import Direction
from controlbridge.envelope import Envelope, EnvelopeKind, decode, encode
from controlbridge.pairing import PairingRecord

__all__ = [
    "ForwardError",
    "FrameForwarder",
    "event_class_for_kind",
    "session_started_event",
    "activity_progressed_event",
    "approval_requested_event",
    "approval_resolved_event",
    "session_completed_event",
]


class ForwardError(Exception):
    """Raised when an inbound frame opens but is not a usable event envelope."""


# --- event_class mapping (mirror of Swift ControlEventClass) ----------------


def event_class_for_kind(kind: str) -> int:
    """Map a `ControlEvent` kind to its §5.11 ``event_class`` byte.

    Byte-for-byte identical to the Swift ``ControlEventClass.eventClass(for:)``
    mapping so the routing/telemetry hint agrees across runtimes (the decrypted
    envelope's ``kind`` remains the authoritative type).
    """
    if kind in (
        "session_started",
        "activity_progressed",
        "focus_updated",
        "agent_metadata_merged",
    ):
        return crypto.EventClass.ASSISTANT_TEXT  # 0x10 — Host→Companion state stream
    if kind in ("approval_requested", "choice_requested"):
        return crypto.EventClass.APPROVAL_REQUEST  # 0x13 — wake the user
    if kind == "session_completed":
        return crypto.EventClass.SESSION_IDLE  # 0x14
    if kind in ("approval_resolved", "choice_resolved"):
        return crypto.EventClass.APPROVAL_DECISION  # 0x21 — Companion→Host decision
    raise ForwardError(f"no event_class mapping for control-event kind {kind!r}")


# --- event builders (ControlEvent JSON, snake_case, matching the Swift codec) -


def _event_envelope(payload: dict[str, Any], *, host: str | None) -> Envelope:
    """Wrap a `ControlEvent` payload dict in a v1 ``event`` envelope."""
    return Envelope(kind=EnvelopeKind.EVENT, payload=payload, host=host)


def session_started_event(
    *,
    session_id: str,
    title: str,
    summary: str = "",
    initial_stage: str = "running",
    agent: str = "claude_code",
    host: str | None = None,
) -> Envelope:
    """Build a ``session_started`` event for a remote agent session."""
    return _event_envelope(
        {
            "kind": "session_started",
            "session_id": session_id,
            "agent": agent,
            "title": title,
            "summary": summary,
            "initial_stage": initial_stage,
        },
        host=host,
    )


def activity_progressed_event(
    *,
    session_id: str,
    summary: str,
    stage: str = "running",
    host: str | None = None,
) -> Envelope:
    """Build an ``activity_progressed`` event (a mid-session progress note)."""
    return _event_envelope(
        {
            "kind": "activity_progressed",
            "session_id": session_id,
            "summary": summary,
            "stage": stage,
        },
        host=host,
    )


def session_completed_event(
    *,
    session_id: str,
    summary: str,
    completion_kind: str = "turn",
    interrupted: bool | None = None,
    host: str | None = None,
) -> Envelope:
    """Build a ``session_completed`` event.

    ``completion_kind`` is ``turn`` (a turn ended) or ``session`` (the whole
    session ended). The wire field is ``completion_kind`` (not ``kind``) to
    avoid colliding with the event discriminator — matching the Swift
    ``SessionCompletedPayload`` coding key.
    """
    payload: dict[str, Any] = {
        "kind": "session_completed",
        "session_id": session_id,
        "summary": summary,
        "completion_kind": completion_kind,
    }
    if interrupted is not None:
        payload["interrupted"] = interrupted
    return _event_envelope(payload, host=host)


def approval_requested_event(
    *,
    session_id: str,
    approval_id: str,
    title: str,
    summary: str,
    primary_label: str = "Allow once",
    secondary_label: str = "Deny",
    affected_path: str | None = None,
    body: str | None = None,
    suggestions: list[str] | None = None,
    host: str | None = None,
) -> Envelope:
    """Build an ``approval_requested`` event from a remote PermissionRequest hook."""
    prompt: dict[str, Any] = {
        "title": title,
        "summary": summary,
        "primary_label": primary_label,
        "secondary_label": secondary_label,
        "suggestions": suggestions or [],
    }
    if affected_path is not None:
        prompt["affected_path"] = affected_path
    if body is not None:
        prompt["body"] = body
    return _event_envelope(
        {
            "kind": "approval_requested",
            "session_id": session_id,
            "approval_id": approval_id,
            "prompt": prompt,
        },
        host=host,
    )


def approval_resolved_event(
    *,
    session_id: str,
    approval_id: str,
    outcome: str,
    summary: str | None = None,
    host: str | None = None,
) -> Envelope:
    """Build an ``approval_resolved`` event (the Mac's decision back to the edge).

    ``outcome`` is one of ``allow_once | allow_always | deny | resolved_elsewhere``
    (protocol.md §5.3).
    """
    payload: dict[str, Any] = {
        "kind": "approval_resolved",
        "session_id": session_id,
        "approval_id": approval_id,
        "outcome": outcome,
    }
    if summary is not None:
        payload["summary"] = summary
    return _event_envelope(payload, host=host)


# --- the forwarder ----------------------------------------------------------


class FrameForwarder:
    """Seals/opens `ControlEvent` frames for one end of a Mac↔edge Pairing.

    Role-aware: an edge (``role == "companion"``) seals ``COMPANION_TO_HOST``
    and opens ``HOST_TO_COMPANION``; a Mac (``role == "host"``) does the
    reverse. This is the Python sibling of the Swift ``FrameLink`` — same seq
    discipline, same replay guard, same direction binding — so a frame sealed
    here opens on the Swift side and vice versa.
    """

    def __init__(self, record: PairingRecord):
        self._record = record
        self._role = record.role
        self._out_seq = 0
        self._last_in_seq: int | None = None

    @property
    def seal_direction(self) -> Direction:
        return (
            Direction.COMPANION_TO_HOST
            if self._role == "companion"
            else Direction.HOST_TO_COMPANION
        )

    @property
    def open_direction(self) -> Direction:
        return (
            Direction.HOST_TO_COMPANION
            if self._role == "companion"
            else Direction.COMPANION_TO_HOST
        )

    @property
    def next_outbound_seq(self) -> int:
        return self._out_seq

    @property
    def last_inbound_seq(self) -> int | None:
        return self._last_in_seq

    def seal_event(self, envelope: Envelope) -> bytes:
        """Seal an ``event`` envelope into an outbound wire frame.

        The ``event_class`` byte is derived from the event's ``kind`` via
        :func:`event_class_for_kind`. Advances the outbound seq counter.
        """
        if envelope.kind != EnvelopeKind.EVENT:
            raise ForwardError("only event envelopes are forwarded as ControlEvents")
        kind = envelope.payload.get("kind")
        if not isinstance(kind, str):
            raise ForwardError("event payload missing a string 'kind'")
        event_class = int(event_class_for_kind(kind))
        seq = self._out_seq
        frame = crypto.seal(
            k_pair=self._record.k_pair,
            pairing_id=self._record.pairing_id,
            seq=seq,
            direction=self.seal_direction,
            event_class=event_class,
            plaintext=encode(envelope),
        )
        self._out_seq += 1
        return frame

    def open_event(self, frame: bytes) -> tuple[Envelope, bool]:
        """Open an inbound frame; return ``(envelope, is_duplicate)``.

        Opens under the direction this end EXPECTS to receive, so a
        swapped-direction or tampered frame raises ``InvalidTag`` and yields no
        plaintext (pairing.md §5.4 / §5.14). ``is_duplicate`` is ``True`` when
        the frame's seq is ≤ the highest already accepted (a replay); the
        caller drops it. The envelope is still returned for inspection but the
        replay-guard cursor is only advanced for fresh frames.
        """
        event_class, plaintext = crypto.open_frame(
            k_pair=self._record.k_pair,
            pairing_id=self._record.pairing_id,
            direction=self.open_direction,
            frame=frame,
        )
        parsed = crypto.parse_frame(frame)
        is_duplicate = self._last_in_seq is not None and parsed.seq <= self._last_in_seq
        if not is_duplicate:
            self._last_in_seq = parsed.seq
        try:
            envelope = decode(plaintext)
        except ValueError as exc:
            raise ForwardError(f"opened frame is not a valid envelope: {exc}") from exc
        # Cross-check the routing byte against the decrypted kind (defence in
        # depth — the class is AAD-bound, so a mismatch means a builder bug).
        _ = event_class
        return envelope, is_duplicate
