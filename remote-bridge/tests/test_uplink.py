"""Relay uplink tests (ssh-bridge.md §5.1 / §5.5, pairing.md §5.7).

Exercises the framing / resume / backoff LOGIC against an in-memory fake
transport — no real socket, no ``websockets``. The real ``websockets.connect``
adapter (``WebsocketsTransport.connect``) needs a deployed or ``wrangler dev``
relay and a valid bearer token, so it is INTEGRATION-ONLY and deliberately not
exercised here (deferred integration item).

What is covered:

* room socket URL composition matches the real worker route,
* RESUME frame shape + RESET parse (the Hub's control-frame contract),
* ResumeTracker keeps the running-max inbound seq and resets on RESET,
* Backoff doubles, clamps to the max, and resets to the floor,
* Uplink sends RESUME on (re)connect, routes binary frames to the sink,
  observes seq for resume, applies RESET, reconnects with backoff, and
  requeues a frame whose send failed.
"""

from __future__ import annotations

import asyncio

import pytest

from controlbridge import crypto
from controlbridge.uplink import (
    Backoff,
    ResetSignal,
    ResumeTracker,
    Uplink,
    build_resume_frame,
    parse_control_frame,
    room_socket_url,
)

# We drive the async run loop with asyncio.run() rather than pytest-asyncio so
# the suite stays stdlib-only (matching the phase-1 zero-extra-dep posture).


def run(coro):
    """Run an async test body to completion on a fresh event loop."""
    return asyncio.run(coro)


# ---------------------------------------------------------------------------
# URL helper — must match relay/src/worker.ts (/room/<id>/socket).
# ---------------------------------------------------------------------------


def test_room_socket_url_matches_worker_route() -> None:
    url = room_socket_url("wss://relay.control-tower.example", "abc123")
    assert url == "wss://relay.control-tower.example/room/abc123/socket"


def test_room_socket_url_trims_trailing_slash() -> None:
    url = room_socket_url("ws://127.0.0.1:8787/", "room-x")
    assert url == "ws://127.0.0.1:8787/room/room-x/socket"


def test_room_socket_url_has_no_edge_v1() -> None:
    # Guard against regressing to the retired /edge/v1 path that has no handler.
    url = room_socket_url("wss://h", "r")
    assert "/edge/v1" not in url
    assert url.endswith("/room/r/socket")


# ---------------------------------------------------------------------------
# Control-frame contract (pairing.md §5.7).
# ---------------------------------------------------------------------------


def test_build_resume_frame_shape() -> None:
    import json

    obj = json.loads(build_resume_frame(7))
    assert obj == {"kind": "resume", "since": 7}


def test_build_resume_frame_rejects_negative() -> None:
    with pytest.raises(ValueError):
        build_resume_frame(-1)


def test_parse_reset_frame() -> None:
    raw = '{"kind":"reset","need_full_sync":true,"reason":"outbox_overflow"}'
    signal = parse_control_frame(raw)
    assert isinstance(signal, ResetSignal)
    assert signal.reason == "outbox_overflow"


def test_parse_non_reset_text_returns_none() -> None:
    assert parse_control_frame('{"kind":"resume","since":3}') is None
    assert parse_control_frame("not json at all") is None
    assert parse_control_frame("[1,2,3]") is None
    assert parse_control_frame('{"kind":"reset"}') is None  # missing need_full_sync


# ---------------------------------------------------------------------------
# ResumeTracker (pairing.md §5.4 / §5.7).
# ---------------------------------------------------------------------------


def test_resume_tracker_keeps_running_max() -> None:
    t = ResumeTracker()
    assert t.resume_since() == 0
    t.observe_inbound(5)
    assert t.resume_since() == 5
    t.observe_inbound(3)  # stale/replayed lower seq must not regress
    assert t.resume_since() == 5
    t.observe_inbound(9)
    assert t.resume_since() == 9


def test_resume_tracker_reset_clears_cursor() -> None:
    t = ResumeTracker()
    t.observe_inbound(42)
    t.on_reset()
    assert t.resume_since() == 0


def test_resume_tracker_default_inbound_direction_is_host_to_companion() -> None:
    # The edge is the companion leg, so it RECEIVES Host->Companion frames.
    assert ResumeTracker().inbound_direction == crypto.Direction.HOST_TO_COMPANION


# ---------------------------------------------------------------------------
# Backoff (ssh-bridge.md §5.5).
# ---------------------------------------------------------------------------


def test_backoff_doubles_and_clamps_without_jitter() -> None:
    b = Backoff(initial=1.0, maximum=60.0, jitter=0.0)
    seen = [b.next_delay() for _ in range(8)]
    assert seen == [1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 60.0, 60.0]


def test_backoff_reset_returns_to_floor() -> None:
    b = Backoff(initial=1.0, maximum=60.0, jitter=0.0)
    b.next_delay()
    b.next_delay()
    assert b.peek_base() == 4.0
    b.reset()
    assert b.peek_base() == 1.0
    assert b.next_delay() == 1.0


def test_backoff_jitter_within_bounds_and_clamped() -> None:
    # Deterministic RNG at the extremes proves the jitter window and the clamp.
    lo = Backoff(initial=10.0, maximum=60.0, jitter=0.5, rng=lambda: 0.0)
    # factor = 1 - 0.5 = 0.5 -> 10 * 0.5 = 5.0
    assert lo.next_delay() == 5.0
    hi = Backoff(initial=10.0, maximum=60.0, jitter=0.5, rng=lambda: 1.0)
    # factor = 1 + 0.5 = 1.5 -> 10 * 1.5 = 15.0
    assert hi.next_delay() == 15.0
    # Clamp: base grows past max; a high-jitter draw is still capped at max.
    clamp = Backoff(initial=50.0, maximum=60.0, jitter=0.5, rng=lambda: 1.0)
    assert clamp.next_delay() == 60.0  # 50 * 1.5 = 75 -> clamped to 60


def test_backoff_rejects_bad_params() -> None:
    with pytest.raises(ValueError):
        Backoff(initial=0)
    with pytest.raises(ValueError):
        Backoff(initial=10, maximum=5)
    with pytest.raises(ValueError):
        Backoff(initial=1, jitter=1.0)


# ---------------------------------------------------------------------------
# In-memory fake transport.
# ---------------------------------------------------------------------------


class FakeTransport:
    """An in-memory :class:`~controlbridge.uplink.Transport` for the run loop.

    ``inbound`` is the script of messages ``recv`` yields (bytes or str). Once
    the script is exhausted ``recv`` raises ``ConnectionClosed`` to simulate a
    disconnect — what drives the Uplink's reconnect path — unless ``linger`` is
    set, in which case ``recv`` parks until :meth:`close` (so a send loop has a
    deterministic window to drain first). ``sent_text`` / ``sent_bytes`` record
    what the loop wrote.
    """

    class ConnectionClosed(Exception):
        pass

    def __init__(self, inbound=None, *, fail_send_bytes=False, linger=False):
        self._inbound = list(inbound or [])
        self.sent_text: list[str] = []
        self.sent_bytes: list[bytes] = []
        self.closed = False
        self._fail_send_bytes = fail_send_bytes
        self._linger = linger
        self._closed_evt = asyncio.Event()

    async def send_text(self, text: str) -> None:
        self.sent_text.append(text)

    async def send_bytes(self, data: bytes) -> None:
        if self._fail_send_bytes:
            raise FakeTransport.ConnectionClosed("send failed")
        self.sent_bytes.append(data)

    async def recv(self):
        if self._inbound:
            return self._inbound.pop(0)
        if self._linger:
            # Stay connected until explicitly closed, so a concurrent send loop
            # has a deterministic window to drain before the session unwinds.
            await self._closed_evt.wait()
        # Script exhausted (or closed) -> simulate the Hub closing the socket.
        raise FakeTransport.ConnectionClosed("eof")

    async def close(self) -> None:
        self.closed = True
        self._closed_evt.set()


def _frame(seq: int, event_class: int = int(crypto.EventClass.APPROVAL_REQUEST)) -> bytes:
    """A structurally-valid wire frame (we only need byte0 + the BE seq here)."""
    return (
        bytes([event_class])
        + seq.to_bytes(8, "big")
        + b"\x00" * crypto.NONCE_LEN
        + b"\x00" * (crypto.TAG_LEN + 4)  # dummy ct||tag, never decrypted
    )


# ---------------------------------------------------------------------------
# Uplink run loop.
# ---------------------------------------------------------------------------


def test_uplink_sends_resume_and_routes_frames() -> None:
    async def body() -> None:
        received: list[bytes] = []
        f1 = _frame(seq=1)
        f2 = _frame(seq=2)
        transport = FakeTransport(inbound=[f1, f2])

        async def connect(url, bearer):
            return transport

        async def sink(frame: bytes) -> None:
            received.append(frame)

        resume = ResumeTracker()
        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            resume=resume,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=1,  # one connect, then exhausted after disconnect
        )
        await asyncio.wait_for(up.run(), timeout=2.0)

        # RESUME sent first, since=0 (nothing seen yet).
        assert transport.sent_text == [build_resume_frame(0)]
        # Both binary frames reached the sink.
        assert received == [f1, f2]
        # Resume cursor advanced to the highest inbound seq.
        assert resume.resume_since() == 2
        assert transport.closed is True

    run(body())


def test_uplink_resume_since_uses_prior_cursor_on_reconnect() -> None:
    async def body() -> None:
        # First connection sees seq=5 then disconnects; second connection must
        # RESUME since=5.
        transports = [
            FakeTransport(inbound=[_frame(seq=5)]),
            FakeTransport(inbound=[]),
        ]
        calls = {"n": 0}

        async def connect(url, bearer):
            t = transports[calls["n"]]
            calls["n"] += 1
            return t

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=2,
        )
        await asyncio.wait_for(up.run(), timeout=2.0)

        assert transports[0].sent_text == [build_resume_frame(0)]
        assert transports[1].sent_text == [build_resume_frame(5)]
        assert up.connect_count == 2

    run(body())


def test_uplink_applies_reset_control_frame() -> None:
    async def body() -> None:
        reset_text = (
            '{"kind":"reset","need_full_sync":true,"reason":"outbox_overflow"}'
        )
        transport = FakeTransport(inbound=[_frame(seq=7), reset_text])

        async def connect(url, bearer):
            return transport

        async def sink(frame: bytes) -> None:
            pass

        resume = ResumeTracker()
        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            resume=resume,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=1,
        )
        await asyncio.wait_for(up.run(), timeout=2.0)

        # seq 7 observed, then RESET wiped the cursor back to 0.
        assert resume.resume_since() == 0

    run(body())


def test_uplink_reconnects_with_backoff() -> None:
    async def body() -> None:
        # Three short-lived connections, each disconnecting immediately.
        async def connect(url, bearer):
            return FakeTransport(inbound=[])  # immediate EOF -> disconnect

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=3,
        )
        await asyncio.wait_for(up.run(), timeout=2.0)
        assert up.connect_count == 3

    run(body())


def test_uplink_connect_failure_backs_off_and_retries() -> None:
    async def body() -> None:
        attempts = {"n": 0}

        async def connect(url, bearer):
            attempts["n"] += 1
            if attempts["n"] == 1:
                raise RuntimeError("connect refused")
            return FakeTransport(inbound=[])

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=3,
        )
        await asyncio.wait_for(up.run(), timeout=2.0)
        # First attempt failed to connect; later attempts opened a transport.
        assert attempts["n"] >= 2
        assert up.connect_count >= 1

    run(body())


def test_uplink_requeues_frame_on_send_failure() -> None:
    async def body() -> None:
        # send_bytes fails: the queued frame must survive for the next cycle.
        # ``linger`` keeps the session open so the send loop reaches the queued
        # frame deterministically before the session unwinds.
        failing = FakeTransport(inbound=[], fail_send_bytes=True, linger=True)

        async def connect(url, bearer):
            return failing

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=1,
        )
        await up.enqueue(b"outbound-1")
        await asyncio.wait_for(up.run(), timeout=2.0)
        # The frame was never successfully sent (send failed) ...
        assert failing.sent_bytes == []
        # ... and it is still queued for a future cycle (requeued, not lost).
        assert up._outbox.qsize() == 1

    run(body())


def test_uplink_sends_queued_frame_when_healthy() -> None:
    async def body() -> None:
        # ``linger`` keeps the session open so the send loop has a deterministic
        # window to drain the queued frame before we close + unwind.
        transport = FakeTransport(inbound=[], linger=True)

        async def connect(url, bearer):
            return transport

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
            max_reconnects=1,
        )
        await up.enqueue(b"hello-frame")
        runner = asyncio.create_task(up.run())
        # Poll until the send loop drains the frame, then close to unwind.
        for _ in range(200):
            if transport.sent_bytes:
                break
            await asyncio.sleep(0.005)
        assert b"hello-frame" in transport.sent_bytes
        await transport.close()  # unblock recv -> session ends -> run exits
        await asyncio.wait_for(runner, timeout=2.0)

    run(body())


def test_uplink_stop_exits_run_loop() -> None:
    async def body() -> None:
        # A lingering transport parks in recv until closed — exactly how a real
        # websockets connection behaves. stop() must close it to unwind recv.
        transport = FakeTransport(inbound=[], linger=True)

        async def connect(url, bearer):
            return transport

        async def sink(frame: bytes) -> None:
            pass

        up = Uplink(
            url="wss://h/room/r/socket",
            bearer_token="tok",
            connect=connect,
            on_frame=sink,
            backoff=Backoff(initial=0.001, maximum=0.001, jitter=0.0),
        )
        task = asyncio.create_task(up.run())
        await asyncio.sleep(0.05)  # let it connect + park in recv
        up.stop()  # must close the transport, unblocking recv
        await asyncio.wait_for(task, timeout=1.0)
        assert transport.closed is True

    run(body())
