"""Relay WS uplink client for the edge daemon (ssh-bridge.md §5.1 / §5.5).

The edge holds ONE persistent WebSocket to the Bridge Hub's Pairing-room
socket (``GET /room/<room_id>/socket``, bearer-authenticated). Over it the
edge sends and receives OPAQUE frame bytes — the Hub is a blind carrier and
never decrypts (pairing.md §5.10). Control-plane RESUME / RESET frames ride
the same socket as JSON *text* (pairing.md §5.7); ciphertext frames ride as
*binary*. This split is exactly what the Hub's ``PairRoom.webSocketMessage``
keys on (``typeof message === "string"`` ⇒ control frame).

Topology: the edge is a leaf of the Mac Host (one Pairing per remote, no
direct iPhone<->remote path — ssh-bridge.md §5.1). The edge occupies the
``companion`` leg of the room and presents the companion bearer token; the
Mac is the ``host``.

Design split (so the LOGIC is unit-testable without a network):

* :class:`ResumeTracker` — owns the per-direction last-seen seq, builds the
  RESUME control frame, and interprets RESET (pairing.md §5.7).
* :class:`Backoff` — jittered exponential reconnect schedule reusing the
  daemon's ``RECONNECT_INITIAL_S`` / ``RECONNECT_MAX_S`` budgets
  (ssh-bridge.md §5.5). Reset to the floor on a successful round-trip.
* :class:`Transport` (Protocol) — the minimal async send/recv/close surface
  the run loop needs. :class:`WebsocketsTransport` is the thin real adapter
  over ``websockets.connect``; tests supply an in-memory fake.
* :class:`Uplink` — the run loop: connect, send RESUME, pump frames, and
  reconnect with backoff on any disconnect. All the framing / resume /
  backoff decisions live here and in the helpers above, none in the adapter.

Fail-open invariant (ssh-bridge.md §5.5): the uplink is decoupled from the
hook loopback. The local Unix socket the hook talks to is owned by the
daemon's ``serve()`` loop and never blocks on this uplink — if the relay is
unreachable the hook still fails open in milliseconds.

Clean-room: implemented only from the in-repo memos and the public
``websockets`` library docs. No code or identifiers from MioIsland or
open-vibe-island.
"""

from __future__ import annotations

import asyncio
import json
import random
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Protocol

from controlbridge.crypto import Direction
from controlbridge.daemon import RECONNECT_INITIAL_S, RECONNECT_MAX_S

__all__ = [
    "RECONNECT_JITTER",
    "Backoff",
    "ResumeTracker",
    "ResetSignal",
    "Transport",
    "WebsocketsTransport",
    "Uplink",
    "room_socket_url",
    "build_resume_frame",
    "parse_control_frame",
]

# Jitter factor for reconnect backoff. pairing.md §5.14 pins the Hub-side
# randomizationFactor at 0.5; we mirror it so the edge does not herd against
# the relay during a network blip.
RECONNECT_JITTER = 0.5


# ---------------------------------------------------------------------------
# URL helper.
# ---------------------------------------------------------------------------


def room_socket_url(relay_base: str, room_id: str) -> str:
    """Build the Pairing-room socket URL (worker route ``/room/<id>/socket``).

    ``relay_base`` is the scheme+host (e.g. ``wss://relay.control-tower.example``
    or ``ws://127.0.0.1:8787`` under ``wrangler dev``); any trailing slash is
    trimmed. The path matches the ACTUAL relay route in ``relay/src/worker.ts``
    (``segs[0] === "room" && sub === "socket"``) — NOT the retired
    ``/edge/v1``, which has no handler.
    """
    base = relay_base.rstrip("/")
    return f"{base}/room/{room_id}/socket"


# ---------------------------------------------------------------------------
# Control-frame helpers (pairing.md §5.7). These are the Hub's protocol
# surface, NOT E2E ciphertext, so they are plain JSON text frames.
# ---------------------------------------------------------------------------


def build_resume_frame(since: int) -> str:
    """Build the RESUME control frame text the Hub's ``handleControlFrame`` reads.

    Shape per pairing.md §5.7 and the Hub's ``isControlFrame``:
    ``{"kind":"resume","since":<seq>}``. ``since`` is the last seq this side
    has already seen on its INBOUND direction; the Hub replays outbox frames
    with seq > since toward us.
    """
    if since < 0:
        raise ValueError("resume 'since' must be >= 0")
    return json.dumps({"kind": "resume", "since": since}, separators=(",", ":"))


@dataclass(frozen=True)
class ResetSignal:
    """A parsed RESET control frame from the Hub (pairing.md §5.7)."""

    reason: str


def parse_control_frame(text: str) -> ResetSignal | None:
    """Parse an inbound text frame; return a :class:`ResetSignal` or ``None``.

    The Hub sends RESET (``{"kind":"reset","need_full_sync":true,...}``) when a
    RESUME gap exceeds its outbox (pairing.md §5.7 / §5.14). Any text frame we
    don't recognise as a control frame returns ``None`` and is treated as an
    opaque upper-layer payload by the caller. We never raise on junk text — the
    edge must stay live (ssh-bridge.md §5.5).
    """
    try:
        obj = json.loads(text)
    except (ValueError, TypeError):
        return None
    if not isinstance(obj, dict):
        return None
    if obj.get("kind") == "reset" and obj.get("need_full_sync") is True:
        reason = obj.get("reason")
        return ResetSignal(reason=str(reason) if isinstance(reason, str) else "")
    return None


# ---------------------------------------------------------------------------
# Resume tracking (pairing.md §5.4 / §5.7).
# ---------------------------------------------------------------------------


class ResumeTracker:
    """Tracks the last-seen INBOUND seq so a reconnect can request the gap.

    The Hub assigns a monotonic per-direction seq to every forwarded frame
    (``PairRoom.bumpSeqAndCount``). The edge's inbound direction depends on its
    role: as the ``companion`` leg it RECEIVES Host→Companion frames
    (:data:`Direction.HOST_TO_COMPANION`). We record the highest inbound seq we
    have observed so :meth:`resume_since` can build the RESUME frame.

    NOTE: the seq carried in a wire frame is the AAD-bound per-direction
    counter (crypto frame byte 1..8). The caller feeds us that value after a
    successful :func:`controlbridge.crypto.open_frame` (or at least after a
    structural :func:`controlbridge.crypto.parse_frame`).
    """

    def __init__(self, *, inbound_direction: Direction = Direction.HOST_TO_COMPANION):
        self._inbound = inbound_direction
        self._last_inbound_seq = 0

    @property
    def inbound_direction(self) -> Direction:
        return self._inbound

    @property
    def last_inbound_seq(self) -> int:
        return self._last_inbound_seq

    def observe_inbound(self, seq: int) -> None:
        """Record an inbound frame's seq, keeping the running maximum.

        We keep the max rather than blindly overwriting because the Hub's
        outbox replay may interleave with live frames; a stale lower seq must
        not regress the resume point.
        """
        if seq > self._last_inbound_seq:
            self._last_inbound_seq = seq

    def resume_since(self) -> int:
        """Return the ``since`` value for the next RESUME (last seen inbound seq)."""
        return self._last_inbound_seq

    def on_reset(self) -> None:
        """Apply a RESET: the Hub dropped our backlog; restart the resume point.

        After a RESET the edge must pull a fresh snapshot from the Mac at the
        application layer (ssh-bridge.md §5.7); at the transport layer we reset
        the resume cursor to 0 so the next RESUME asks for everything the Hub
        still holds.
        """
        self._last_inbound_seq = 0


# ---------------------------------------------------------------------------
# Jittered exponential backoff (ssh-bridge.md §5.5).
# ---------------------------------------------------------------------------


class Backoff:
    """Jittered exponential reconnect backoff (ssh-bridge.md §5.5).

    Schedule: ``initial, 2*initial, 4*initial, … capped at maximum``, each
    delay multiplied by a uniform jitter in ``[1-jitter, 1+jitter]`` and then
    clamped to ``maximum``. :meth:`reset` returns to the floor and is called
    after a successful round-trip (a frame received), per §5.5.

    The deterministic schedule (jitter aside) is exposed via :meth:`peek_base`
    so tests can assert the doubling/cap without depending on the RNG.
    """

    def __init__(
        self,
        *,
        initial: float = RECONNECT_INITIAL_S,
        maximum: float = RECONNECT_MAX_S,
        jitter: float = RECONNECT_JITTER,
        rng: Callable[[], float] | None = None,
    ):
        if initial <= 0:
            raise ValueError("initial backoff must be > 0")
        if maximum < initial:
            raise ValueError("maximum backoff must be >= initial")
        if not 0 <= jitter < 1:
            raise ValueError("jitter must be in [0, 1)")
        self._initial = initial
        self._maximum = maximum
        self._jitter = jitter
        self._rng = rng if rng is not None else random.random
        self._base = initial

    def peek_base(self) -> float:
        """The current (pre-jitter) base delay that :meth:`next_delay` will use."""
        return self._base

    def next_delay(self) -> float:
        """Return the next jittered delay (seconds) and advance the schedule.

        The returned value is the base delay scaled by jitter, clamped to
        ``[0, maximum]``; the *base* then doubles (capped at ``maximum``) for
        the following call.
        """
        base = self._base
        if self._jitter == 0:
            delay = base
        else:
            # Uniform multiplier in [1-jitter, 1+jitter].
            factor = (1 - self._jitter) + self._rng() * (2 * self._jitter)
            delay = base * factor
        delay = min(max(delay, 0.0), self._maximum)
        self._base = min(base * 2, self._maximum)
        return delay

    def reset(self) -> None:
        """Reset the base delay to the floor (after a successful round-trip)."""
        self._base = self._initial


# ---------------------------------------------------------------------------
# Transport abstraction.
# ---------------------------------------------------------------------------


class Transport(Protocol):
    """Minimal async transport the :class:`Uplink` run loop needs.

    ``recv`` yields either ``bytes`` (an opaque ciphertext frame) or ``str``
    (a JSON control frame) — exactly the duality the Hub speaks. ``recv``
    raises on disconnect; the run loop catches it and reconnects.
    """

    async def send_bytes(self, data: bytes) -> None: ...

    async def send_text(self, text: str) -> None: ...

    async def recv(self) -> bytes | str: ...

    async def close(self) -> None: ...


class WebsocketsTransport:
    """Thin adapter over a live ``websockets`` connection (real-network only).

    The whole point of the :class:`Transport` split is that this class is the
    ONLY place that touches the network; everything testable lives in the
    helpers above and in :class:`Uplink`. Constructing one requires an already
    connected ``websockets`` client connection (see :meth:`connect`).

    INTEGRATION-ONLY: exercising :meth:`connect` needs a deployed or
    ``wrangler dev`` relay and a valid bearer token, so it is excluded from the
    unit gate (see tests/test_uplink.py) and listed as a deferred integration
    item.
    """

    def __init__(self, connection: object):
        self._conn = connection

    @classmethod
    async def connect(
        cls,
        url: str,
        *,
        bearer_token: str,
        open_timeout: float = 10.0,
    ) -> WebsocketsTransport:
        """Open a bearer-authenticated WS to ``url`` and wrap it.

        Imported lazily so the module imports cleanly even where ``websockets``
        is absent (the helpers + fake-transport tests do not need it). The
        bearer goes in the ``Authorization`` header the Hub's ``authorize``
        reads (pairRoom.ts).
        """
        import websockets

        conn = await websockets.connect(
            url,
            additional_headers={"Authorization": f"Bearer {bearer_token}"},
            open_timeout=open_timeout,
            max_size=2 << 20,
        )
        return cls(conn)

    async def send_bytes(self, data: bytes) -> None:
        await self._conn.send(data)  # type: ignore[attr-defined]

    async def send_text(self, text: str) -> None:
        await self._conn.send(text)  # type: ignore[attr-defined]

    async def recv(self) -> bytes | str:
        return await self._conn.recv()  # type: ignore[attr-defined,no-any-return]

    async def close(self) -> None:
        try:
            await self._conn.close()  # type: ignore[attr-defined]
        except Exception:  # noqa: BLE001 — close must never raise upward.
            pass


# A connect-factory: given (url, bearer) returns an open Transport. The real
# one is ``WebsocketsTransport.connect``; tests inject one returning a fake.
ConnectFn = Callable[[str, str], Awaitable[Transport]]

# Inbound-frame sink: called with each opaque ciphertext frame (bytes). It is
# the boundary back into the daemon's demultiplexer; the uplink itself stays
# crypto-agnostic beyond reading the seq for resume tracking.
FrameSink = Callable[[bytes], Awaitable[None]]


class Uplink:
    """Drives one persistent room-socket connection with resume + backoff.

    Responsibilities (ssh-bridge.md §5.1 / §5.5, pairing.md §5.7):

    * connect via the injected :data:`ConnectFn`,
    * on (re)connect, send a RESUME control frame so the Hub replays the
      backlog past our last-seen inbound seq,
    * pump inbound messages: binary ⇒ opaque frame (observe seq for resume,
      hand to the sink); text ⇒ control frame (RESET resets the cursor),
    * send outbound opaque frames queued by the daemon,
    * on any disconnect, back off (jittered) and reconnect; reset the backoff
      after the first successful inbound frame.

    The class is fully driveable with an in-memory fake transport: nothing
    here imports ``websockets`` or opens a socket. The real socket is supplied
    by :meth:`WebsocketsTransport.connect` wired in as the :data:`ConnectFn`.
    """

    def __init__(
        self,
        *,
        url: str,
        bearer_token: str,
        connect: ConnectFn,
        on_frame: FrameSink,
        resume: ResumeTracker | None = None,
        backoff: Backoff | None = None,
        seq_of_frame: Callable[[bytes], int] | None = None,
        max_reconnects: int | None = None,
    ):
        self._url = url
        self._bearer = bearer_token
        self._connect = connect
        self._on_frame = on_frame
        self._resume = resume if resume is not None else ResumeTracker()
        self._backoff = backoff if backoff is not None else Backoff()
        self._seq_of_frame = seq_of_frame if seq_of_frame is not None else _seq_be
        self._max_reconnects = max_reconnects

        self._outbox: asyncio.Queue[bytes] = asyncio.Queue()
        self._stop = asyncio.Event()
        self._transport: Transport | None = None
        self._connect_count = 0

    # -- public API ----------------------------------------------------------

    def stop(self) -> None:
        """Signal the run loop to exit, breaking any blocked recv.

        Setting the event unwinds the backoff sleep and stops the loop from
        starting a new cycle. To also unblock a recv that is parked inside
        ``transport.recv()`` we eagerly close the active transport — the recv
        then raises and the recv loop returns. Closing is fire-and-forget;
        ``run`` closes again in its ``finally`` (idempotent).
        """
        self._stop.set()
        transport = self._transport
        if transport is not None:
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                loop = None
            if loop is not None:
                loop.create_task(transport.close())

    async def enqueue(self, frame: bytes) -> None:
        """Queue an opaque ciphertext frame for the next connected cycle.

        Non-blocking from the caller's perspective beyond the queue put; the
        daemon's hook path never awaits a network round-trip here (fail-open).
        """
        await self._outbox.put(frame)

    @property
    def connect_count(self) -> int:
        """How many transport connections have been opened (test introspection)."""
        return self._connect_count

    async def run(self) -> None:
        """Run the connect/pump/reconnect loop until :meth:`stop`.

        Each iteration opens one transport, runs a single connected session,
        and — unless stopped or the reconnect ceiling is hit — sleeps a
        jittered backoff before retrying. ``max_reconnects`` bounds the loop so
        tests terminate; production passes ``None`` (run forever).
        """
        reconnects = 0
        while not self._stop.is_set():
            try:
                transport = await self._connect(self._url, self._bearer)
            except Exception:  # noqa: BLE001 — any connect failure ⇒ back off.
                if not await self._sleep_backoff():
                    return
                reconnects += 1
                if self._reconnect_exhausted(reconnects):
                    return
                continue

            self._transport = transport
            self._connect_count += 1
            try:
                await self._run_session(transport)
            finally:
                await transport.close()
                self._transport = None

            if self._stop.is_set():
                return
            if not await self._sleep_backoff():
                return
            reconnects += 1
            if self._reconnect_exhausted(reconnects):
                return

    # -- connected session ---------------------------------------------------

    async def _run_session(self, transport: Transport) -> None:
        """Pump one connected session until either loop ends or we're stopped.

        The recv and send loops run concurrently; the session ends as soon as
        EITHER finishes (a disconnect surfaces in recv; a send failure surfaces
        in send). We then close the transport to unwind whichever loop is still
        parked, so a failed send tears the whole session down and triggers a
        reconnect rather than leaving the recv loop blocked forever.
        """
        # First thing on every (re)connect: ask the Hub to replay our gap.
        await transport.send_text(build_resume_frame(self._resume.resume_since()))

        recv_task = asyncio.create_task(self._recv_loop(transport))
        send_task = asyncio.create_task(self._send_loop(transport))
        try:
            await asyncio.wait(
                {recv_task, send_task}, return_when=asyncio.FIRST_COMPLETED
            )
        finally:
            # Closing unblocks a parked recv; cancel covers the other loop.
            await transport.close()
            for task in (recv_task, send_task):
                task.cancel()
                try:
                    await task
                except asyncio.CancelledError:
                    pass

    async def _recv_loop(self, transport: Transport) -> None:
        """Receive until the transport raises (disconnect) or we stop."""
        while not self._stop.is_set():
            try:
                message = await transport.recv()
            except Exception:  # noqa: BLE001 — disconnect ⇒ return to reconnect.
                return
            await self._dispatch(message)

    async def _dispatch(self, message: bytes | str) -> None:
        """Route one inbound message: control text vs opaque ciphertext bytes."""
        if isinstance(message, str):
            signal = parse_control_frame(message)
            if isinstance(signal, ResetSignal):
                self._resume.on_reset()
            # Unrecognised text frames are opaque upper-layer payloads; the
            # transport layer ignores them (the daemon's demux can subscribe
            # separately if a text channel is ever used).
            return

        # Binary ⇒ opaque ciphertext frame. Track its seq for resume, then
        # hand it to the daemon's demultiplexer. A successful inbound frame is
        # the "successful round-trip" that resets the backoff (§5.5).
        try:
            seq = self._seq_of_frame(message)
        except Exception:  # noqa: BLE001 — a malformed frame must not kill the loop.
            seq = -1
        if seq >= 0:
            self._resume.observe_inbound(seq)
        self._backoff.reset()
        await self._on_frame(message)

    async def _send_loop(self, transport: Transport) -> None:
        """Drain the outbox to the transport until cancelled or send fails."""
        while True:
            frame = await self._outbox.get()
            try:
                await transport.send_bytes(frame)
            except Exception:  # noqa: BLE001 — send failure ⇒ requeue, end session.
                # Put the frame back so the next connected cycle retries it,
                # then end this send loop; the recv loop will also unwind.
                await self._outbox.put(frame)
                return

    # -- backoff plumbing ----------------------------------------------------

    async def _sleep_backoff(self) -> bool:
        """Sleep the next backoff delay, interruptible by :meth:`stop`.

        Returns ``False`` if stopped during the sleep (caller should exit),
        ``True`` otherwise.
        """
        delay = self._backoff.next_delay()
        try:
            await asyncio.wait_for(self._stop.wait(), timeout=delay)
            # _stop fired during the sleep.
            return False
        except asyncio.TimeoutError:
            return True

    def _reconnect_exhausted(self, reconnects: int) -> bool:
        return self._max_reconnects is not None and reconnects >= self._max_reconnects


# ---------------------------------------------------------------------------
# internal helpers
# ---------------------------------------------------------------------------


def _seq_be(frame: bytes) -> int:
    """Read the per-direction seq from a wire frame WITHOUT decrypting.

    Wire layout (crypto.py): byte 0 = event_class; bytes 1..8 = seq (8 BE).
    A frame too short to contain the seq field yields -1 so the caller skips
    resume tracking rather than crashing (the AEAD open, if attempted later,
    would reject it anyway).
    """
    if len(frame) < 9:
        return -1
    return int.from_bytes(frame[1:9], "big")
