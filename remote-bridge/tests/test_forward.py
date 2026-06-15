"""Edge↔Mac event forwarding round-trip (forward.py).

Proves the remote-SSH approve/deny path at the crypto + envelope layer,
entirely in-process: a remote edge (the ``companion`` leg) seals a
``ControlEvent`` frame, the Mac (the ``host`` leg) opens it, resolves the
approval, and seals the decision back — all under a derived ``K_pair`` with
the real AES-256-GCM codec. No relay, no sockets (those are the deferred
network integration). The byte contract here is identical to the Swift
``FrameLink``, so the same frames cross between runtimes (see the pinned
cross-runtime vector in the Swift ``CryptoInteropKATTests``).
"""

from __future__ import annotations

import os

import pytest
from cryptography.exceptions import InvalidTag

from controlbridge import crypto
from controlbridge import pairing as pairing_mod
from controlbridge.crypto import Direction
from controlbridge.envelope import EnvelopeKind
from controlbridge.forward import (
    ForwardError,
    FrameForwarder,
    approval_requested_event,
    approval_resolved_event,
    event_class_for_kind,
    session_started_event,
)

SESSION_ID = "alex-mbp:claude_code:remote-7f3a"
PAIRING_ID = "pair-ssh-forward-0001"


def matched_pair():
    """Derive a Mac(host) + edge(companion) pair sharing one ``K_pair``."""
    mac_secret, mac_pub = crypto.generate_keypair()
    edge_secret, edge_pub = crypto.generate_keypair()
    room_id = os.urandom(crypto.ROOM_ID_LEN)
    edge_rec = pairing_mod.derive_pairing(
        peer_pubkey=mac_pub, room_id=room_id, pairing_id=PAIRING_ID,
        edge_secret=edge_secret, role="companion")
    mac_rec = pairing_mod.derive_pairing(
        peer_pubkey=edge_pub, room_id=room_id, pairing_id=PAIRING_ID,
        edge_secret=mac_secret, role="host")
    return edge_rec, mac_rec


def test_matched_pair_shares_key_and_fingerprint():
    edge_rec, mac_rec = matched_pair()
    assert edge_rec.k_pair == mac_rec.k_pair
    assert edge_rec.fingerprint == mac_rec.fingerprint
    assert edge_rec.role == "companion"
    assert mac_rec.role == "host"


def test_forwarder_directions_by_role():
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)
    assert edge.seal_direction == Direction.COMPANION_TO_HOST
    assert edge.open_direction == Direction.HOST_TO_COMPANION
    assert mac.seal_direction == Direction.HOST_TO_COMPANION
    assert mac.open_direction == Direction.COMPANION_TO_HOST


def test_approval_request_round_trips_edge_to_mac():
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)

    env = approval_requested_event(
        session_id=SESSION_ID, approval_id="ap-1",
        title="Run shell command",
        summary="wants to run `rm -rf build/`",
        affected_path="build/")
    frame = edge.seal_event(env)

    # The relay would route on byte 0 only: an approval-request class.
    assert crypto.read_event_class(frame) == int(crypto.EventClass.APPROVAL_REQUEST)

    opened, is_dup = mac.open_event(frame)
    assert not is_dup
    assert opened.kind == EnvelopeKind.EVENT
    assert opened.payload["kind"] == "approval_requested"
    assert opened.payload["session_id"] == SESSION_ID
    assert opened.payload["approval_id"] == "ap-1"
    assert opened.payload["prompt"]["affected_path"] == "build/"


def test_directive_round_trips_mac_to_edge():
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)

    env = approval_resolved_event(
        session_id=SESSION_ID, approval_id="ap-1", outcome="allow_once")
    frame = mac.seal_event(env)

    assert crypto.read_event_class(frame) == int(crypto.EventClass.APPROVAL_DECISION)

    opened, is_dup = edge.open_event(frame)
    assert not is_dup
    assert opened.payload["kind"] == "approval_resolved"
    assert opened.payload["approval_id"] == "ap-1"
    assert opened.payload["outcome"] == "allow_once"


def test_full_remote_approve_loop():
    """session_started + approval_requested up, approval_resolved back down."""
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)

    # Edge reports the remote session, then an approval need.
    started = mac.open_event(edge.seal_event(
        session_started_event(session_id=SESSION_ID, title="remote-build")))[0]
    requested = mac.open_event(edge.seal_event(approval_requested_event(
        session_id=SESSION_ID, approval_id="ap-9",
        title="Run shell", summary="rm -rf build")))[0]
    assert started.payload["kind"] == "session_started"
    assert requested.payload["approval_id"] == "ap-9"

    # Mac (driven by the iPhone) resolves; the directive flows back to the edge.
    directive = edge.open_event(mac.seal_event(approval_resolved_event(
        session_id=SESSION_ID, approval_id="ap-9", outcome="deny")))[0]
    assert directive.payload["kind"] == "approval_resolved"
    assert directive.payload["outcome"] == "deny"


def test_outbound_seq_is_monotonic_from_zero():
    edge_rec, _ = matched_pair()
    edge = FrameForwarder(edge_rec)
    a = edge.seal_event(session_started_event(session_id=SESSION_ID, title="s"))
    b = edge.seal_event(session_started_event(session_id=SESSION_ID, title="s"))
    assert crypto.parse_frame(a).seq == 0
    assert crypto.parse_frame(b).seq == 1
    assert edge.next_outbound_seq == 2


def test_replayed_frame_is_flagged_duplicate():
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)
    frame = edge.seal_event(session_started_event(session_id=SESSION_ID, title="s"))
    _, first = mac.open_event(frame)
    _, second = mac.open_event(frame)
    assert first is False
    assert second is True
    assert mac.last_inbound_seq == 0


def test_wrong_direction_frame_is_rejected():
    edge_rec, _ = matched_pair()
    edge = FrameForwarder(edge_rec)
    other_edge = FrameForwarder(edge_rec)  # same key, also a companion leg
    frame = edge.seal_event(session_started_event(session_id=SESSION_ID, title="s"))
    # A companion-sealed (COMPANION_TO_HOST) frame cannot be opened by a peer
    # that expects to RECEIVE HOST_TO_COMPANION — the AAD direction differs.
    with pytest.raises(InvalidTag):
        other_edge.open_event(frame)


def test_tampered_ciphertext_is_rejected():
    edge_rec, mac_rec = matched_pair()
    edge = FrameForwarder(edge_rec)
    mac = FrameForwarder(mac_rec)
    frame = bytearray(edge.seal_event(
        session_started_event(session_id=SESSION_ID, title="s")))
    frame[crypto._CT_OFF] ^= 0xFF  # flip a ciphertext byte
    with pytest.raises(InvalidTag):
        mac.open_event(bytes(frame))


def test_event_class_mapping_matches_swift():
    assert event_class_for_kind("session_started") == 0x10
    assert event_class_for_kind("activity_progressed") == 0x10
    assert event_class_for_kind("approval_requested") == 0x13
    assert event_class_for_kind("choice_requested") == 0x13
    assert event_class_for_kind("session_completed") == 0x14
    assert event_class_for_kind("approval_resolved") == 0x21
    assert event_class_for_kind("choice_resolved") == 0x21
    with pytest.raises(ForwardError):
        event_class_for_kind("not_a_kind")
