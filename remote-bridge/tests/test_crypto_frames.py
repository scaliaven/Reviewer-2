"""Crypto frame contract tests (pairing.md §5.3 / §5.4 / §5.11).

Covers the canonical frame contract that must stay byte-compatible with the
Swift ``FrameCodec``:

* seal -> open round-trip,
* tampered-byte rejection (InvalidTag, no plaintext),
* wrong-direction rejection,
* wrong-seq rejection,
* two-party X25519 agreement yielding an equal K_pair,
* a pinned HKDF fixed vector.
"""

from __future__ import annotations

import pytest
from cryptography.exceptions import InvalidTag

from controlbridge.crypto import (
    HKDF_INFO,
    KEY_LEN,
    NONCE_LEN,
    ROOM_ID_LEN,
    TAG_LEN,
    Direction,
    EventClass,
    derive_k_pair,
    fingerprint,
    generate_keypair,
    open_frame,
    parse_frame,
    read_event_class,
    seal,
    shared_secret,
)

# A throwaway 32-byte test key — NOT a real K_pair. Distinct from the HKDF
# fixed vector so the round-trip tests do not accidentally depend on it.
_TEST_KEY = bytes(range(0x20, 0x40))
_PAIRING_ID = "9f1c0b2a-0000-4000-8000-000000000001"
_ROOM_ID = bytes([0xAA] * ROOM_ID_LEN)


def test_constants_match_contract() -> None:
    assert KEY_LEN == 32
    assert NONCE_LEN == 12
    assert TAG_LEN == 16
    assert ROOM_ID_LEN == 16
    assert HKDF_INFO == b"control-tower v1 pair"
    assert int(Direction.HOST_TO_COMPANION) == 0x01
    assert int(Direction.COMPANION_TO_HOST) == 0x02


def test_seal_open_roundtrip() -> None:
    plaintext = b'{"hook":"PermissionRequest","tool":"Bash"}'
    frame = seal(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        seq=42,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.APPROVAL_REQUEST,
        plaintext=plaintext,
    )
    event_class, recovered = open_frame(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        direction=Direction.HOST_TO_COMPANION,
        frame=frame,
    )
    assert event_class == int(EventClass.APPROVAL_REQUEST)
    assert recovered == plaintext


def test_wire_layout_is_canonical() -> None:
    """byte0=event_class, bytes1..8=seq BE, bytes9..20=nonce, rest=ct||tag."""
    seq = 0x0102030405060708
    frame = seal(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        seq=seq,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.ASSISTANT_TEXT,
        plaintext=b"hi",
    )
    # Byte 0 is the only byte the relay reads.
    assert frame[0] == int(EventClass.ASSISTANT_TEXT)
    assert read_event_class(frame) == int(EventClass.ASSISTANT_TEXT)
    # Bytes 1..8 are the big-endian seq.
    assert frame[1:9] == seq.to_bytes(8, "big")
    # Bytes 9..20 are the 12-byte nonce.
    parsed = parse_frame(frame)
    assert parsed.nonce == frame[9:21]
    assert len(parsed.nonce) == NONCE_LEN
    # Remainder is ciphertext || 16-byte tag; for 2 bytes plaintext -> 18 bytes.
    assert len(parsed.ciphertext_and_tag) == 2 + TAG_LEN
    assert frame[21:] == parsed.ciphertext_and_tag


def test_fresh_nonce_per_seal() -> None:
    """Two seals of the same plaintext must draw distinct nonces (never reuse)."""
    common = dict(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        seq=7,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.ASSISTANT_TEXT,
        plaintext=b"same",
    )
    a = seal(**common)
    b = seal(**common)
    assert parse_frame(a).nonce != parse_frame(b).nonce
    assert a != b


def test_tampered_byte_rejected() -> None:
    """Flipping any ciphertext bit must raise InvalidTag and yield no plaintext."""
    frame = bytearray(
        seal(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            seq=5,
            direction=Direction.HOST_TO_COMPANION,
            event_class=EventClass.TOOL_RESULT,
            plaintext=b"sensitive-output",
        )
    )
    # Tamper with a byte inside the ciphertext||tag region.
    frame[25] ^= 0x01
    with pytest.raises(InvalidTag):
        open_frame(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            direction=Direction.HOST_TO_COMPANION,
            frame=bytes(frame),
        )


def test_tampered_event_class_rejected() -> None:
    """Rewriting byte 0 (event_class) breaks the AAD -> InvalidTag."""
    frame = bytearray(
        seal(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            seq=11,
            direction=Direction.HOST_TO_COMPANION,
            event_class=EventClass.APPROVAL_REQUEST,
            plaintext=b"approve?",
        )
    )
    frame[0] = int(EventClass.ASSISTANT_TEXT)  # relay-style rewrite
    with pytest.raises(InvalidTag):
        open_frame(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            direction=Direction.HOST_TO_COMPANION,
            frame=bytes(frame),
        )


def test_wrong_direction_rejected() -> None:
    """Opening with the wrong expected direction must fail the tag check."""
    frame = seal(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        seq=99,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.ASSISTANT_TEXT,
        plaintext=b"delta",
    )
    with pytest.raises(InvalidTag):
        open_frame(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            direction=Direction.COMPANION_TO_HOST,  # wrong leg
            frame=frame,
        )


def test_wrong_seq_rejected() -> None:
    """A frame whose seq bytes are altered must fail (seq is in the AAD)."""
    frame = bytearray(
        seal(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            seq=100,
            direction=Direction.HOST_TO_COMPANION,
            event_class=EventClass.ASSISTANT_TEXT,
            plaintext=b"ordered",
        )
    )
    # Bump the low seq byte; parse_frame will read seq=101, AAD won't match.
    frame[8] ^= 0x01
    assert parse_frame(bytes(frame)).seq == 101
    with pytest.raises(InvalidTag):
        open_frame(
            k_pair=_TEST_KEY,
            pairing_id=_PAIRING_ID,
            direction=Direction.HOST_TO_COMPANION,
            frame=bytes(frame),
        )


def test_wrong_pairing_id_rejected() -> None:
    """The pairing_id is bound into the AAD; a different one must not open."""
    frame = seal(
        k_pair=_TEST_KEY,
        pairing_id=_PAIRING_ID,
        seq=1,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.ASSISTANT_TEXT,
        plaintext=b"x",
    )
    with pytest.raises(InvalidTag):
        open_frame(
            k_pair=_TEST_KEY,
            pairing_id="00000000-0000-4000-8000-000000000002",
            direction=Direction.HOST_TO_COMPANION,
            frame=frame,
        )


def test_two_party_x25519_agreement_yields_equal_k_pair() -> None:
    """Host and Companion independently derive the SAME K_pair (pairing.md §5.2-§5.3)."""
    host_secret, host_pub = generate_keypair()
    companion_secret, companion_pub = generate_keypair()

    host_shared = shared_secret(host_secret, companion_pub)
    companion_shared = shared_secret(companion_secret, host_pub)
    assert host_shared == companion_shared
    assert len(host_shared) == 32

    k_host = derive_k_pair(host_shared, _ROOM_ID)
    k_companion = derive_k_pair(companion_shared, _ROOM_ID)
    assert k_host == k_companion
    assert len(k_host) == KEY_LEN

    # And the fingerprint both sides render is identical (pairing.md §5.2 step 6).
    assert fingerprint(k_host, _ROOM_ID) == fingerprint(k_companion, _ROOM_ID)

    # A frame sealed by the Host opens on the Companion under the shared key.
    frame = seal(
        k_pair=k_host,
        pairing_id=_PAIRING_ID,
        seq=1,
        direction=Direction.HOST_TO_COMPANION,
        event_class=EventClass.ASSISTANT_TEXT,
        plaintext=b"hello from host",
    )
    _, recovered = open_frame(
        k_pair=k_companion,
        pairing_id=_PAIRING_ID,
        direction=Direction.HOST_TO_COMPANION,
        frame=frame,
    )
    assert recovered == b"hello from host"


def test_hkdf_fixed_vector() -> None:
    """Pinned HKDF vector: fixed shared secret + fixed room_id -> exact K_pair.

    IKM   = bytes(range(32))      (00 01 .. 1f)
    salt  = 16 x 0xAA             (raw room-id bytes)
    info  = b"control-tower v1 pair"
    L     = 32

    The expected value was computed once with the cryptography library and
    pinned here; if either the salt-is-raw-bytes rule or the info label drifts,
    this fails — which is exactly the cross-implementation guard we want.
    """
    ikm = bytes(range(32))
    room_id = bytes([0xAA] * ROOM_ID_LEN)
    expected = bytes.fromhex(
        "e524a12bf60e3ee421f5b2dcddf1950dadb9803ab6c306a3ba10a8f3062fb80b"
    )
    assert derive_k_pair(ikm, room_id) == expected


def test_fingerprint_fixed_vector() -> None:
    """Pinned fingerprint for the same fixed K_pair + room_id (pairing.md §5.2 step 6)."""
    k_pair = bytes.fromhex(
        "e524a12bf60e3ee421f5b2dcddf1950dadb9803ab6c306a3ba10a8f3062fb80b"
    )
    room_id = bytes([0xAA] * ROOM_ID_LEN)
    fp = fingerprint(k_pair, room_id)
    assert len(fp) == 6
    assert fp == bytes.fromhex("fb35bca4129e")


def test_derive_k_pair_rejects_wrong_room_id_length() -> None:
    with pytest.raises(ValueError, match="room_id"):
        derive_k_pair(bytes(32), b"too-short")


def test_seal_rejects_wrong_key_length() -> None:
    with pytest.raises(ValueError, match="k_pair"):
        seal(
            k_pair=b"short",
            pairing_id=_PAIRING_ID,
            seq=0,
            direction=Direction.HOST_TO_COMPANION,
            event_class=EventClass.ASSISTANT_TEXT,
            plaintext=b"x",
        )
