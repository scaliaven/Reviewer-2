"""Edge-side pairing tests (ssh-bridge.md §5.4, pairing.md §5.2-§5.3).

Covers the networking-free core of the handshake:

* K_pair derivation against the canonical KAT vector (so the edge derives the
  SAME key the Swift Host derives — byte-compatible per the shared vector),
* fingerprint compute + compare (match accepted, mismatch rejected),
* round-trip persistence to a 0600 file in a 0700 dir under a tmp HOME,
* load returns the same record; corrupt/missing files return None,
* room_id normalisation (UUID string / compact hex / raw bytes).

The Hub claim/confirm POSTs are PHASE-2 (need a reachable relay) and are NOT
exercised here — they are a deferred integration item.
"""

from __future__ import annotations

import json
import os
import stat

import pytest

from controlbridge import crypto, pairing

# Shared canonical vector — identical bytes to tests/test_kat_interop.py and
# the Swift KAT. The edge plays the COMPANION leg, so its secret is the
# "companion" private key and the Mac's pubkey is the "host" pubkey.
HOST_PUB_HEX = "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f"
COMPANION_PRIV_HEX = (
    "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
)
ROOM_ID_HEX = "000102030405060708090a0b0c0d0e0f"
ROOM_ID_UUID = "00010203-0405-0607-0809-0a0b0c0d0e0f"
PAIRING_ID = "pair-kat-0001"
EXPECTED_KPAIR_HEX = (
    "29534d7dd61da66dc11e31c7a46e514b1cb06d95d83869346cb6c1917977bdc3"
)
EXPECTED_FINGERPRINT_HEX = "095b90eb6b86"


def _h(s: str) -> bytes:
    return bytes.fromhex(s)


def _edge_secret() -> object:
    return crypto.secret_from_raw(_h(COMPANION_PRIV_HEX))


# ---------------------------------------------------------------------------
# room_id normalisation.
# ---------------------------------------------------------------------------


def test_room_id_to_raw_accepts_uuid_string() -> None:
    assert pairing.room_id_to_raw(ROOM_ID_UUID) == _h(ROOM_ID_HEX)


def test_room_id_to_raw_accepts_compact_hex() -> None:
    assert pairing.room_id_to_raw(ROOM_ID_HEX) == _h(ROOM_ID_HEX)


def test_room_id_to_raw_accepts_raw_bytes() -> None:
    raw = _h(ROOM_ID_HEX)
    assert pairing.room_id_to_raw(raw) == raw


def test_room_id_to_raw_rejects_wrong_length() -> None:
    with pytest.raises(pairing.PairingError):
        pairing.room_id_to_raw("00010203")  # 4 bytes, not 16


def test_room_id_to_raw_rejects_non_hex() -> None:
    with pytest.raises(pairing.PairingError):
        pairing.room_id_to_raw("not-a-hex-room-id-value-here-xxxx")


# ---------------------------------------------------------------------------
# Derivation — byte-compatible with the canonical vector.
# ---------------------------------------------------------------------------


def test_derive_matches_canonical_kpair_and_fingerprint() -> None:
    record = pairing.derive_pairing(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_UUID,
        pairing_id=PAIRING_ID,
        edge_secret=_edge_secret(),
    )
    assert record.k_pair == _h(EXPECTED_KPAIR_HEX)
    assert record.fingerprint == _h(EXPECTED_FINGERPRINT_HEX)
    assert record.fingerprint_hex() == EXPECTED_FINGERPRINT_HEX
    assert record.role == "companion"
    assert record.room_id_raw == _h(ROOM_ID_HEX)
    assert record.peer_pubkey == _h(HOST_PUB_HEX)


def test_derive_with_fresh_keypair_is_self_consistent() -> None:
    # No pinned secret: a fresh edge keypair still yields a usable K_pair
    # whose fingerprint recomputes from (k_pair, room_id).
    record = pairing.derive_pairing(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_HEX,
        pairing_id="fresh-1",
    )
    assert len(record.k_pair) == crypto.KEY_LEN
    assert record.fingerprint == crypto.fingerprint(record.k_pair, record.room_id_raw)
    assert len(record.edge_secret_raw) == crypto.KEY_LEN


def test_derive_rejects_bad_peer_pubkey_length() -> None:
    with pytest.raises(pairing.PairingError):
        pairing.derive_pairing(
            peer_pubkey=b"\x00" * 31,
            room_id=ROOM_ID_HEX,
            pairing_id="x",
        )


def test_derive_rejects_empty_pairing_id() -> None:
    with pytest.raises(pairing.PairingError):
        pairing.derive_pairing(
            peer_pubkey=_h(HOST_PUB_HEX),
            room_id=ROOM_ID_HEX,
            pairing_id="",
        )


# ---------------------------------------------------------------------------
# Fingerprint confirmation gate (pairing.md §5.2 step 6-7).
# ---------------------------------------------------------------------------


def test_matching_expected_fingerprint_accepts() -> None:
    record = pairing.derive_pairing(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_HEX,
        pairing_id=PAIRING_ID,
        edge_secret=_edge_secret(),
        expected_fingerprint=EXPECTED_FINGERPRINT_HEX,
    )
    assert record.fingerprint == _h(EXPECTED_FINGERPRINT_HEX)


def test_matching_expected_fingerprint_bytes_accepts() -> None:
    record = pairing.derive_pairing(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_HEX,
        pairing_id=PAIRING_ID,
        edge_secret=_edge_secret(),
        expected_fingerprint=_h(EXPECTED_FINGERPRINT_HEX),
    )
    assert record.fingerprint_hex() == EXPECTED_FINGERPRINT_HEX


def test_mismatched_expected_fingerprint_rejects() -> None:
    with pytest.raises(pairing.FingerprintMismatch):
        pairing.derive_pairing(
            peer_pubkey=_h(HOST_PUB_HEX),
            room_id=ROOM_ID_HEX,
            pairing_id=PAIRING_ID,
            edge_secret=_edge_secret(),
            expected_fingerprint="ffffffffffff",
        )


def test_bad_expected_fingerprint_length_raises() -> None:
    with pytest.raises(pairing.PairingError):
        pairing.derive_pairing(
            peer_pubkey=_h(HOST_PUB_HEX),
            room_id=ROOM_ID_HEX,
            pairing_id=PAIRING_ID,
            edge_secret=_edge_secret(),
            expected_fingerprint="00",  # 1 byte, not 6
        )


# ---------------------------------------------------------------------------
# Persistence — 0600 file, 0700 dir, under a tmp HOME.
# ---------------------------------------------------------------------------


@pytest.fixture()
def tmp_home(tmp_path, monkeypatch):
    """Point ``Path.home()`` at a throwaway dir so we never touch real keys."""
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    # Path.home() consults HOME on POSIX; be explicit in case of odd configs.
    monkeypatch.setattr(pairing.Path, "home", classmethod(lambda cls: home))
    return home


def _record() -> pairing.PairingRecord:
    return pairing.derive_pairing(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_HEX,
        pairing_id=PAIRING_ID,
        edge_secret=_edge_secret(),
    )


def test_save_writes_0600_file_in_0700_dir(tmp_home) -> None:
    record = _record()
    dest = pairing.save_pairing(record)

    assert dest == pairing.site_key_path()
    assert dest.parent == pairing.edge_keys_dir()
    assert dest.is_file()

    file_mode = stat.S_IMODE(os.stat(dest).st_mode)
    assert file_mode == 0o600, oct(file_mode)
    dir_mode = stat.S_IMODE(os.stat(dest.parent).st_mode)
    assert dir_mode == 0o700, oct(dir_mode)


def test_save_then_load_roundtrips(tmp_home) -> None:
    saved = _record()
    pairing.save_pairing(saved)
    loaded = pairing.load_pairing()
    assert loaded is not None
    assert loaded.pairing_id == saved.pairing_id
    assert loaded.k_pair == saved.k_pair
    assert loaded.peer_pubkey == saved.peer_pubkey
    assert loaded.room_id_raw == saved.room_id_raw
    assert loaded.fingerprint == saved.fingerprint
    assert loaded.edge_secret_raw == saved.edge_secret_raw
    assert loaded.role == "companion"


def test_saved_file_is_valid_json_with_hex_fields(tmp_home) -> None:
    pairing.save_pairing(_record())
    blob = json.loads(pairing.site_key_path().read_text(encoding="utf-8"))
    assert blob["pairing_id"] == PAIRING_ID
    assert blob["k_pair"] == EXPECTED_KPAIR_HEX
    assert blob["room_id"] == ROOM_ID_HEX
    assert blob["fingerprint"] == EXPECTED_FINGERPRINT_HEX
    assert blob["role"] == "companion"


def test_load_missing_returns_none(tmp_home) -> None:
    assert pairing.load_pairing() is None


def test_load_corrupt_returns_none(tmp_home) -> None:
    path = pairing.site_key_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_text("{ this is not valid json", encoding="utf-8")
    assert pairing.load_pairing() is None


def test_save_overwrites_loose_perms(tmp_home) -> None:
    path = pairing.site_key_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Pre-existing file with world-readable perms.
    path.write_text("{}", encoding="utf-8")
    os.chmod(path, 0o644)
    pairing.save_pairing(_record())
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600


def test_pair_with_peer_derives_and_persists(tmp_home) -> None:
    record = pairing.pair_with_peer(
        peer_pubkey=_h(HOST_PUB_HEX),
        room_id=ROOM_ID_UUID,
        pairing_id=PAIRING_ID,
        bearer_token="tok-abc",
    )
    # NOTE: pair_with_peer uses a FRESH edge keypair by default; K_pair depends
    # on that secret, so it is NOT the canonical vector here. Assert structural
    # validity + round-trip identity instead.
    assert len(record.k_pair) == crypto.KEY_LEN
    assert record.fingerprint == crypto.fingerprint(record.k_pair, record.room_id_raw)
    assert record.bearer_token == "tok-abc"
    loaded = pairing.load_pairing()
    assert loaded is not None
    assert loaded.bearer_token == "tok-abc"
    assert loaded.k_pair == record.k_pair


def test_pair_with_peer_fingerprint_gate_blocks_persist(tmp_home) -> None:
    with pytest.raises(pairing.FingerprintMismatch):
        pairing.pair_with_peer(
            peer_pubkey=_h(HOST_PUB_HEX),
            room_id=ROOM_ID_HEX,
            pairing_id=PAIRING_ID,
            expected_fingerprint="ffffffffffff",
        )
    # Nothing persisted on a rejected pairing.
    assert pairing.load_pairing() is None
