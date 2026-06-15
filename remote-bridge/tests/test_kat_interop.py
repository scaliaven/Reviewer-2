"""Cross-runtime known-answer test (KAT) for the unified pairing crypto.

Every constant here is a SHARED canonical vector: the exact same bytes are
pinned in the Swift ``ControlCore`` test ``CryptoInteropKATTests.swift``. The
vector was produced once (full X25519 ECDH path, fixed nonce) and is decoded
here by ``controlbridge.crypto``. If either implementation drifts on ANY
byte-level decision — X25519 clamping, the HKDF salt/info, the fingerprint
hash input, the AAD field order/endianness, or the wire-frame offsets — one of
these assertions fails.

A Host (Swift) and this remote edge (Python) MUST seal/open each other's frames
without the relay translating anything (docs/design/pairing.md §5.3 / §5.4 /
§5.11; docs/design/ssh-bridge.md §5.4).
"""

from __future__ import annotations

import pytest

from controlbridge import crypto

# --- The shared canonical vector (identical to the Swift KAT) ---------------

HOST_PRIV_HEX = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
COMPANION_PRIV_HEX = (
    "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
)
COMPANION_PUB_HEX = (
    "79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a"
)
HOST_PUB_HEX = "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f"
ROOM_ID_HEX = "000102030405060708090a0b0c0d0e0f"
PAIRING_ID = "pair-kat-0001"
SEQ = 1
DIRECTION = crypto.Direction.HOST_TO_COMPANION
EVENT_CLASS = int(crypto.EventClass.APPROVAL_REQUEST)  # 0x13

EXPECTED_KPAIR_HEX = (
    "29534d7dd61da66dc11e31c7a46e514b1cb06d95d83869346cb6c1917977bdc3"
)
EXPECTED_FINGERPRINT_HEX = "095b90eb6b86"
PLAINTEXT_HEX = (
    "7b226b696e64223a22617070726f76616c5f726571756573746564222c22746f"
    "6f6c223a2242617368227d"
)
FRAME_HEX = (
    "130000000000000001000102030405060708090a0b"
    "2da133dd613f90e1f269119576afb27fa931b52785dfc2b976576eb995292a30"
    "17a1547580e3808939f8e07b2bb403208f608c22b834bc91e6847e"
)


def _h(s: str) -> bytes:
    return bytes.fromhex(s)


def _k_pair() -> bytes:
    """Re-derive K_pair via the full ECDH+HKDF path from the pinned keys."""
    host_secret = crypto.secret_from_raw(_h(HOST_PRIV_HEX))
    ikm = crypto.shared_secret(host_secret, _h(COMPANION_PUB_HEX))
    return crypto.derive_k_pair(ikm, _h(ROOM_ID_HEX))


# --- 1. ECDH is symmetric and the pinned public keys are correct ------------


def test_pinned_public_keys_match_private_keys():
    host = crypto.secret_from_raw(_h(HOST_PRIV_HEX))
    companion = crypto.secret_from_raw(_h(COMPANION_PRIV_HEX))
    assert host.public_key().public_bytes_raw() == _h(HOST_PUB_HEX)
    assert companion.public_key().public_bytes_raw() == _h(COMPANION_PUB_HEX)


def test_ecdh_is_symmetric():
    host = crypto.secret_from_raw(_h(HOST_PRIV_HEX))
    companion = crypto.secret_from_raw(_h(COMPANION_PRIV_HEX))
    ikm_h = crypto.shared_secret(host, _h(COMPANION_PUB_HEX))
    ikm_c = crypto.shared_secret(companion, _h(HOST_PUB_HEX))
    assert ikm_h == ikm_c


# --- 2. KDF + fingerprint match the pinned vector ---------------------------


def test_k_pair_matches_vector():
    assert _k_pair() == _h(EXPECTED_KPAIR_HEX)


def test_fingerprint_matches_vector():
    fp = crypto.fingerprint(_k_pair(), _h(ROOM_ID_HEX))
    assert fp == _h(EXPECTED_FINGERPRINT_HEX)


# --- 3. open the pinned frame (wire + AAD + AES-GCM) ------------------------


def test_opens_pinned_frame():
    event_class, plaintext = crypto.open_frame(
        k_pair=_k_pair(),
        pairing_id=PAIRING_ID,
        direction=DIRECTION,
        frame=_h(FRAME_HEX),
    )
    assert event_class == EVENT_CLASS
    assert plaintext == _h(PLAINTEXT_HEX)


def test_routing_header_matches_vector():
    assert crypto.read_event_class(_h(FRAME_HEX)) == EVENT_CLASS
    parsed = crypto.parse_frame(_h(FRAME_HEX))
    assert parsed.seq == SEQ
    assert len(parsed.nonce) == crypto.NONCE_LEN


# --- 4. AAD direction binding holds across the runtime boundary -------------


def test_wrong_expected_direction_is_rejected():
    from cryptography.exceptions import InvalidTag

    with pytest.raises(InvalidTag):
        crypto.open_frame(
            k_pair=_k_pair(),
            pairing_id=PAIRING_ID,
            direction=crypto.Direction.COMPANION_TO_HOST,  # wrong leg
            frame=_h(FRAME_HEX),
        )


# --- 5. round-trip: a freshly sealed frame opens back (Python self-consistency)


def test_python_seal_open_roundtrip():
    k = _k_pair()
    pt = b'{"kind":"user_message","text":"go"}'
    frame = crypto.seal(
        k_pair=k,
        pairing_id=PAIRING_ID,
        seq=2,
        direction=crypto.Direction.COMPANION_TO_HOST,
        event_class=int(crypto.EventClass.USER_MESSAGE),
        plaintext=pt,
    )
    ec, got = crypto.open_frame(
        k_pair=k,
        pairing_id=PAIRING_ID,
        direction=crypto.Direction.COMPANION_TO_HOST,
        frame=frame,
    )
    assert ec == int(crypto.EventClass.USER_MESSAGE)
    assert got == pt
