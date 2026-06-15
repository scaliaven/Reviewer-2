"""Edge-side pairing handshake + key persistence (ssh-bridge.md §5.4).

The remote edge daemon pairs with the **Mac Host**, not with the iPhone:
each remote owns exactly one Pairing with the Mac, and the Mac re-projects
that remote's events down to the Companion. There is no direct
iPhone<->remote path (ssh-bridge.md §5.1 / topology note). In the Bridge
Hub's room model the two endpoints of a Pairing are ``host`` and
``companion``; the Mac is the ``host`` and the edge occupies the
``companion`` leg of the room socket (it presents the companion bearer
token and seals/opens frames under the canonical direction bytes).

This module is the *crypto + persistence* half of the handshake — the part
that is byte-compatible with the Swift Host and unit-testable without any
networking. It does NOT speak HTTP to the Hub's ``/pair/*`` routes; that
network-mediated exchange (POST /pair/claim, fingerprint confirm) is a thin
adapter layered on top (see :func:`pair_with_peer` inputs) and is listed as
a deferred integration item until a relay is reachable.

What this module owns (ssh-bridge.md §5.4 step 2-3, pairing.md §5.2-§5.3):

* Generate the edge X25519 keypair (:func:`controlbridge.crypto.generate_keypair`).
* Derive ``K_pair`` from the Mac peer pubkey + ``room_id``
  (:func:`controlbridge.crypto.derive_k_pair` over
  :func:`controlbridge.crypto.shared_secret`).
* Compute / compare the 6-byte fingerprint
  (:func:`controlbridge.crypto.fingerprint`).
* Persist ``{pairing_id, K_pair, peer_pubkey, room_id, role}`` to a
  ``0600``-mode JSON file under ``~/.control-tower/edge/keys/`` inside a
  ``0700`` directory (ssh-bridge.md §5.4 step 2, "0600-mode file").

Clean-room note: implemented only from the in-repo memos and the
``cryptography`` library docs. No code or identifiers are lifted from
MioIsland or open-vibe-island.
"""

from __future__ import annotations

import json
import os
import tempfile
from dataclasses import dataclass
from pathlib import Path

from controlbridge import crypto

__all__ = [
    "PairingRecord",
    "PairingError",
    "FingerprintMismatch",
    "ROOM_ID_RAW_LEN",
    "edge_keys_dir",
    "site_key_path",
    "room_id_to_raw",
    "derive_pairing",
    "save_pairing",
    "load_pairing",
    "pair_with_peer",
]

# The Hub issues ``room_id`` as a UUIDv4 (pairing.md §5.2). The crypto layer
# needs its 16 RAW bytes for the HKDF salt + fingerprint input (NOT the
# 36-char hex string). We accept either form on the way in and normalise.
ROOM_ID_RAW_LEN = crypto.ROOM_ID_LEN  # 16


class PairingError(Exception):
    """Raised on a structural pairing failure (bad inputs, malformed record)."""


class FingerprintMismatch(PairingError):
    """Raised when the user-confirmed fingerprint does not match the derived one.

    Per pairing.md §5.2 step 6-7 the fingerprint is the out-of-band check that
    defeats a relay-position MITM that swapped pubkeys. If the operator typed a
    fingerprint that disagrees with the one we derived from the Mac's pubkey, we
    refuse to persist anything (ssh-bridge.md §5.4).
    """


# ---------------------------------------------------------------------------
# Filesystem layout — per-user, no root (ssh-bridge.md §5.2 / §5.3 / §5.4).
# ---------------------------------------------------------------------------


def _edge_root() -> Path:
    return Path.home() / ".control-tower"


def edge_keys_dir() -> Path:
    """Return ``~/.control-tower/edge/keys`` (the site-key directory)."""
    return _edge_root() / "edge" / "keys"


def site_key_path() -> Path:
    """Return the persisted site-key file path the daemon reads at boot.

    Matches ``controlbridge.daemon._site_key_path`` so a pairing written here
    is found by ``control-tower-edge start``.
    """
    return edge_keys_dir() / "site.json"


# ---------------------------------------------------------------------------
# room_id normalisation.
# ---------------------------------------------------------------------------


def room_id_to_raw(room_id: str | bytes) -> bytes:
    """Normalise a ``room_id`` to its 16 RAW bytes (the HKDF salt / fp input).

    Accepts the canonical 36-char UUID string (``crypto.ROOM_ID_LEN`` raw
    bytes once hyphens are stripped and hex-decoded), a 32-char un-hyphenated
    hex string, or the 16 raw bytes directly. Raises :class:`PairingError` for
    anything that is not exactly 16 raw bytes once decoded — the crypto layer
    rejects a wrong-length salt and we want the clearer error here.
    """
    if isinstance(room_id, bytes):
        raw = room_id
    else:
        compact = room_id.replace("-", "").strip()
        try:
            raw = bytes.fromhex(compact)
        except ValueError as exc:
            raise PairingError(f"room_id is not valid hex: {room_id!r}") from exc
    if len(raw) != ROOM_ID_RAW_LEN:
        raise PairingError(
            f"room_id must decode to {ROOM_ID_RAW_LEN} raw bytes, got {len(raw)}"
        )
    return raw


# ---------------------------------------------------------------------------
# Persisted record.
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class PairingRecord:
    """The persisted result of a successful edge pairing.

    ``k_pair`` is the 256-bit AES key (pairing.md §5.3); on the remote we hold
    it in a ``0600`` file rather than a Keychain because Linux hosts have no
    uniform secret store (ssh-bridge.md §5.4 step 2 / daemon._load_site_key
    PHASE-2 note). ``role`` records which leg of the Hub room this edge plays
    — the edge is the ``companion`` leg (the Mac is ``host``); see the module
    docstring.
    """

    pairing_id: str
    room_id_raw: bytes
    k_pair: bytes
    peer_pubkey: bytes
    edge_secret_raw: bytes
    fingerprint: bytes
    role: str = "companion"
    bearer_token: str | None = None

    def fingerprint_hex(self) -> str:
        """Return the 6-byte fingerprint as 12 lowercase hex chars."""
        return self.fingerprint.hex()


# ---------------------------------------------------------------------------
# Derivation (transport-agnostic core — unit-testable without networking).
# ---------------------------------------------------------------------------


def derive_pairing(
    *,
    peer_pubkey: bytes,
    room_id: str | bytes,
    pairing_id: str,
    edge_secret: object | None = None,
    expected_fingerprint: bytes | str | None = None,
    role: str = "companion",
    bearer_token: str | None = None,
) -> PairingRecord:
    """Derive a :class:`PairingRecord` from the Mac peer pubkey + ``room_id``.

    This is the pure, networking-free core of the handshake (ssh-bridge.md
    §5.4 step 2-3). The caller supplies what it learned over the wire — the
    Mac's 32-byte X25519 public key, the Hub-issued ``room_id`` and
    ``pairing_id``, and optionally the fingerprint the *operator* confirmed
    out of band — and we:

    1. generate (or reuse) the edge X25519 keypair,
    2. compute the X25519 shared secret against ``peer_pubkey``,
    3. derive ``K_pair`` via HKDF-SHA256 (salt = ``room_id`` raw, info =
       ``control-tower v1 pair``, L = 32),
    4. compute the 6-byte fingerprint and, if ``expected_fingerprint`` is
       given, compare it constant-time — raising
       :class:`FingerprintMismatch` on disagreement.

    Parameters
    ----------
    peer_pubkey:
        The Mac Host's 32 raw X25519 public-key bytes (received via the Hub
        during ``/pair/claim`` — pairing.md §5.2 step 3).
    room_id:
        The Hub-issued room id, in any form accepted by :func:`room_id_to_raw`.
    pairing_id:
        The Hub-issued pairing id (UUIDv4) minted at ``/pair/confirm``.
    edge_secret:
        Optional pre-generated :class:`X25519PrivateKey` (tests pin one for a
        known-answer vector). When ``None`` a fresh keypair is generated.
    expected_fingerprint:
        Optional out-of-band fingerprint to compare against — 6 raw bytes or
        12 hex chars. When supplied and mismatched, raises
        :class:`FingerprintMismatch` and persists nothing.
    role:
        Which leg of the Hub room this edge plays. Defaults to ``companion``
        (the Mac is ``host``). Recorded for the uplink's direction selection.
    bearer_token:
        Optional Hub-issued bearer token (pairing.md §5.2 step 8) to persist
        alongside the key. The token is NOT key material (pairing.md §5.9).
    """
    if len(peer_pubkey) != crypto.KEY_LEN:
        raise PairingError(
            f"peer_pubkey must be {crypto.KEY_LEN} raw bytes, got {len(peer_pubkey)}"
        )
    if not pairing_id:
        raise PairingError("pairing_id must be non-empty")

    room_id_raw = room_id_to_raw(room_id)

    if edge_secret is None:
        secret, _public_raw = crypto.generate_keypair()
    else:
        secret = edge_secret  # caller-supplied X25519PrivateKey

    ikm = crypto.shared_secret(secret, peer_pubkey)
    k_pair = crypto.derive_k_pair(ikm, room_id_raw)
    fp = crypto.fingerprint(k_pair, room_id_raw)

    if expected_fingerprint is not None:
        want = _coerce_fingerprint(expected_fingerprint)
        # Constant-time compare: the fingerprint is short and public, but a
        # constant-time check costs nothing and avoids a timing side-channel
        # habit (pairing.md §5.2 step 7).
        if not _const_time_eq(want, fp):
            raise FingerprintMismatch(
                "operator-confirmed fingerprint "
                f"{want.hex()} != derived {fp.hex()}"
            )

    edge_secret_raw = crypto.secret_to_raw(secret)
    return PairingRecord(
        pairing_id=pairing_id,
        room_id_raw=room_id_raw,
        k_pair=k_pair,
        peer_pubkey=bytes(peer_pubkey),
        edge_secret_raw=edge_secret_raw,
        fingerprint=fp,
        role=role,
        bearer_token=bearer_token,
    )


# ---------------------------------------------------------------------------
# Persistence — 0600 file in a 0700 dir (ssh-bridge.md §5.4 step 2).
# ---------------------------------------------------------------------------


def save_pairing(record: PairingRecord, *, path: Path | None = None) -> Path:
    """Persist ``record`` to a ``0600`` JSON file in a ``0700`` directory.

    The on-disk shape is a small JSON object with hex-encoded secret fields.
    We write to a temp file in the same directory and ``os.replace`` it into
    place so a crashed write never leaves a half-written key file, and we set
    ``0600`` on the temp file *before* the rename so the secret is never
    briefly world-readable.

    Returns the path written. Default path is :func:`site_key_path`.
    """
    dest = path if path is not None else site_key_path()
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(dest.parent, 0o700)
    except OSError:
        # Pre-existing dir we don't own — leave its mode alone, keep going.
        pass

    blob = {
        "schema": 1,
        "pairing_id": record.pairing_id,
        "role": record.role,
        "room_id": record.room_id_raw.hex(),
        "k_pair": record.k_pair.hex(),
        "peer_pubkey": record.peer_pubkey.hex(),
        "edge_secret": record.edge_secret_raw.hex(),
        "fingerprint": record.fingerprint.hex(),
        "bearer_token": record.bearer_token,
    }
    data = json.dumps(blob, separators=(",", ":")).encode("utf-8")

    # Atomic, never-world-readable write.
    fd, tmp_name = tempfile.mkstemp(
        dir=str(dest.parent), prefix=".site.", suffix=".tmp"
    )
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, dest)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    # Belt-and-braces: ensure the final inode is 0600 even if a prior file
    # at ``dest`` had looser perms and the platform preserved them.
    try:
        os.chmod(dest, 0o600)
    except OSError:
        pass
    return dest


def load_pairing(*, path: Path | None = None) -> PairingRecord | None:
    """Load a persisted :class:`PairingRecord`, or ``None`` if absent/corrupt.

    Mirrors ``daemon._load_site_key`` but returns the strongly-typed record.
    A malformed file returns ``None`` (the caller treats "no usable pairing"
    identically to "not paired") rather than raising — the daemon must still
    fail open and run its local loopback (ssh-bridge.md §5.5).
    """
    src = path if path is not None else site_key_path()
    if not src.is_file():
        return None
    try:
        blob = json.loads(src.read_text(encoding="utf-8"))
        return PairingRecord(
            pairing_id=str(blob["pairing_id"]),
            room_id_raw=bytes.fromhex(blob["room_id"]),
            k_pair=bytes.fromhex(blob["k_pair"]),
            peer_pubkey=bytes.fromhex(blob["peer_pubkey"]),
            edge_secret_raw=bytes.fromhex(blob["edge_secret"]),
            fingerprint=bytes.fromhex(blob["fingerprint"]),
            role=str(blob.get("role", "companion")),
            bearer_token=blob.get("bearer_token"),
        )
    except (OSError, KeyError, ValueError, json.JSONDecodeError):
        return None


# ---------------------------------------------------------------------------
# Convenience: derive + persist in one step (the pair() command's core).
# ---------------------------------------------------------------------------


def pair_with_peer(
    *,
    peer_pubkey: bytes,
    room_id: str | bytes,
    pairing_id: str,
    expected_fingerprint: bytes | str | None = None,
    role: str = "companion",
    bearer_token: str | None = None,
    path: Path | None = None,
) -> PairingRecord:
    """Derive the pairing and persist it; return the record.

    This is the function ``daemon.pair()`` drives once it has obtained the
    Mac's pubkey + room_id + pairing_id from the Hub (ssh-bridge.md §5.4). It
    is deliberately transport-agnostic: the network exchange that fetches
    those inputs lives in the daemon (and behind a PHASE-2 marker until a
    relay is reachable), keeping this layer fully unit-testable.
    """
    record = derive_pairing(
        peer_pubkey=peer_pubkey,
        room_id=room_id,
        pairing_id=pairing_id,
        expected_fingerprint=expected_fingerprint,
        role=role,
        bearer_token=bearer_token,
    )
    save_pairing(record, path=path)
    return record


# ---------------------------------------------------------------------------
# internal helpers
# ---------------------------------------------------------------------------


def _coerce_fingerprint(fp: bytes | str) -> bytes:
    if isinstance(fp, bytes):
        raw = fp
    else:
        try:
            raw = bytes.fromhex(fp.strip())
        except ValueError as exc:
            raise PairingError(f"fingerprint is not valid hex: {fp!r}") from exc
    if len(raw) != crypto.FINGERPRINT_LEN:
        raise PairingError(
            f"fingerprint must be {crypto.FINGERPRINT_LEN} bytes, got {len(raw)}"
        )
    return raw


def _const_time_eq(a: bytes, b: bytes) -> bool:
    """Constant-time bytes comparison (stdlib ``hmac.compare_digest``)."""
    import hmac

    return hmac.compare_digest(a, b)
