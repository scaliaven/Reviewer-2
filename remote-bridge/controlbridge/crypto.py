"""X25519 + HKDF + AES-256-GCM frame crypto for the Control Tower bridge.

This is the canonical frame contract shared by every leg of the bridge —
iOS Companion, Mac Host, and this remote edge daemon. The byte layout here
MUST stay identical to the Swift ``FrameCodec`` so frames sealed on one side
open on the other.

Design sources (clean-room — implemented only from the in-repo memos and the
``cryptography`` library docs):

* Key derivation: ``docs/design/pairing.md`` §5.3 — X25519 shared secret →
  HKDF-SHA256 → 256-bit ``K_pair``. Salt is the 16 *raw* room-id bytes (not
  the 36-char hex string); info is the ASCII literal ``control-tower v1 pair``.
* Fingerprint: ``docs/design/pairing.md`` §5.2 step 6 —
  ``SHA256(K_pair || room_id)[0:6]``.
* Per-frame AEAD: ``docs/design/pairing.md`` §5.4 (unified with
  ``docs/design/ssh-bridge.md`` §5.4) — AES-256-GCM under ``K_pair`` with the
  AAD binding ``pairing_id || seq || direction || event_class``.
* Event-class taxonomy and direction bytes: ``docs/design/pairing.md`` §5.11.

The relay/Hub reads ONLY byte 0 (``event_class``) of a sealed frame for
routing; it never holds key material and cannot decrypt (pairing.md §5.10).
"""

from __future__ import annotations

import hashlib
import os
from dataclasses import dataclass
from enum import IntEnum

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.x25519 import (
    X25519PrivateKey,
    X25519PublicKey,
)
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.serialization import (
    Encoding,
    PrivateFormat,
    PublicFormat,
)

__all__ = [
    "Direction",
    "EventClass",
    "HKDF_INFO",
    "KEY_LEN",
    "NONCE_LEN",
    "ROOM_ID_LEN",
    "TAG_LEN",
    "Frame",
    "generate_keypair",
    "shared_secret",
    "derive_k_pair",
    "fingerprint",
    "seal",
    "open_frame",
]

# --- Sizes / constants (pairing.md §5.3 / §5.4 / §5.11) ---------------------

KEY_LEN = 32  # AES-256 key (256-bit K_pair).
NONCE_LEN = 12  # AES-GCM nonce (96-bit), fresh per frame.
TAG_LEN = 16  # AES-GCM authentication tag (128-bit), appended to ciphertext.
ROOM_ID_LEN = 16  # raw bytes of the room UUID (NOT the 36-char hex string).
SEQ_LEN = 8  # 64-bit unsigned big-endian sequence number.
FINGERPRINT_LEN = 6  # SHA256(K_pair || room_id)[0:6].

# Versioned HKDF ``info`` label. Bumping to "v2" lets us rotate the KDF
# without ambiguity (pairing.md §5.3). Exact ASCII bytes — byte-compatible
# with the Swift side.
HKDF_INFO = b"control-tower v1 pair"

# Wire-frame field offsets (pairing.md §5.4, this repo's canonical layout):
#   byte 0      : event_class (1 byte)        <- relay reads ONLY this
#   bytes 1..8  : seq (8 bytes BE)
#   bytes 9..20 : nonce (12 bytes)
#   bytes 21..  : ciphertext || tag(16 bytes)
_EVENT_CLASS_OFF = 0  # = 0
_SEQ_OFF = 1  # = 1
_NONCE_OFF = _SEQ_OFF + SEQ_LEN  # = 9
_CT_OFF = _NONCE_OFF + NONCE_LEN  # = 21
_HEADER_LEN = _CT_OFF  # bytes before the ciphertext.


class Direction(IntEnum):
    """Frame direction byte, mixed into the AAD (pairing.md §5.4)."""

    HOST_TO_COMPANION = 0x01
    COMPANION_TO_HOST = 0x02


class EventClass(IntEnum):
    """Frame ``event_class`` byte (pairing.md §5.11).

    Byte 0 of every wire frame; the relay routes on it without decrypting.
    Mixed into the AAD so a relay cannot rewrite it without breaking the tag.
    """

    CONTROL = 0x01  # heartbeat / RESUME / RESET (both directions)
    ASSISTANT_TEXT = 0x10  # Host -> Companion: assistant text delta
    TOOL_STARTED = 0x11  # Host -> Companion: tool-call started
    TOOL_RESULT = 0x12  # Host -> Companion: tool-call result
    APPROVAL_REQUEST = 0x13  # Host -> Companion: approval requested
    SESSION_IDLE = 0x14  # Host -> Companion: session ended / idle
    USER_MESSAGE = 0x20  # Companion -> Host: user message
    APPROVAL_DECISION = 0x21  # Companion -> Host: approval decision
    CANCEL = 0x22  # Companion -> Host: cancel / interrupt
    HOST_ACTION = 0x30  # both: allow-listed host action req/resp
    BLOB_HANDLE = 0x40  # both: blob handle (sidecar HTTP fetch)


# --- X25519 keygen + agreement (pairing.md §5.2 step 4) ---------------------


def generate_keypair() -> tuple[X25519PrivateKey, bytes]:
    """Generate an X25519 keypair.

    Returns the private key object plus the 32-byte raw public key (the form
    posted to the peer via the Hub during pairing — pairing.md §5.2).
    """
    secret = X25519PrivateKey.generate()
    public_raw = secret.public_key().public_bytes(
        Encoding.Raw, PublicFormat.Raw
    )
    return secret, public_raw


def secret_to_raw(secret: X25519PrivateKey) -> bytes:
    """Serialise an X25519 private key to its 32 raw bytes (for Keychain storage)."""
    return secret.private_bytes(
        Encoding.Raw, PrivateFormat.Raw, _no_encryption()
    )


def secret_from_raw(raw: bytes) -> X25519PrivateKey:
    """Reconstruct an X25519 private key from its 32 raw bytes."""
    return X25519PrivateKey.from_private_bytes(raw)


def public_from_raw(raw: bytes) -> X25519PublicKey:
    """Reconstruct an X25519 public key from its 32 raw bytes."""
    return X25519PublicKey.from_public_bytes(raw)


def shared_secret(own_secret: X25519PrivateKey, peer_public_raw: bytes) -> bytes:
    """Compute the 32-byte X25519 shared secret (pairing.md §5.2 step 4).

    ``peer_public_raw`` is the peer's 32 raw public-key bytes. Both sides feed
    the result into :func:`derive_k_pair` as the HKDF IKM and arrive at the
    same ``K_pair``.
    """
    return own_secret.exchange(public_from_raw(peer_public_raw))


# --- HKDF -> K_pair (pairing.md §5.3) ---------------------------------------


def derive_k_pair(ikm: bytes, room_id: bytes) -> bytes:
    """Derive the 256-bit ``K_pair`` AES key (pairing.md §5.3).

    ``ikm`` is the 32-byte X25519 shared secret. ``room_id`` MUST be the 16
    RAW bytes of the room UUID (the Hub-issued UUID's bytes, NOT its 36-char
    hex string) — it is used as the HKDF salt. The info label is the exact
    ASCII literal ``control-tower v1 pair``; output length is 32 bytes.
    """
    if len(room_id) != ROOM_ID_LEN:
        raise ValueError(
            f"room_id must be {ROOM_ID_LEN} raw bytes, got {len(room_id)}"
        )
    hkdf = HKDF(
        algorithm=hashes.SHA256(),
        length=KEY_LEN,
        salt=room_id,
        info=HKDF_INFO,
    )
    return hkdf.derive(ikm)


# --- Fingerprint (pairing.md §5.2 step 6) -----------------------------------


def fingerprint(k_pair: bytes, room_id: bytes) -> bytes:
    """Return the 6-byte pairing fingerprint (pairing.md §5.2 step 6).

    ``fp = SHA256(K_pair(32 raw bytes) || room_id(16 raw bytes))[0:6]``.

    Host and Companion MUST render the identical 6 bytes (as 6 emoji / 3
    words) so the user can compare both screens. We return the raw bytes; the
    rendering layer owns the palette mapping.
    """
    if len(k_pair) != KEY_LEN:
        raise ValueError(f"k_pair must be {KEY_LEN} bytes, got {len(k_pair)}")
    if len(room_id) != ROOM_ID_LEN:
        raise ValueError(
            f"room_id must be {ROOM_ID_LEN} raw bytes, got {len(room_id)}"
        )
    return hashlib.sha256(k_pair + room_id).digest()[:FINGERPRINT_LEN]


# --- Per-frame AEAD (pairing.md §5.4) ---------------------------------------


def _build_aad(
    pairing_id: str, seq: int, direction: Direction, event_class: int
) -> bytes:
    """Build the AEAD additional-authenticated-data (pairing.md §5.4).

    ``AAD = pairing_id(UTF-8) || seq(8B BE) || direction(1B) || event_class(1B)``.

    Binding all four into the AAD means a relay that swaps the direction byte,
    rewrites the event_class, or replays under a different seq cannot produce a
    frame that opens — the tag check fails (pairing.md §5.4 / §5.11).
    """
    if not 0 <= seq < (1 << 64):
        raise ValueError("seq must fit in an unsigned 64-bit integer")
    return (
        pairing_id.encode("utf-8")
        + seq.to_bytes(SEQ_LEN, "big")
        + bytes([int(direction)])
        + bytes([int(event_class)])
    )


@dataclass(frozen=True)
class Frame:
    """A parsed wire frame header (the routing-visible fields).

    Holds everything an opener needs besides the key and the direction it
    expects: the ``event_class`` (byte 0, also what the relay routed on), the
    ``seq`` it must rebuild into the AAD, the nonce, and the sealed
    ``ct||tag`` body.
    """

    event_class: int
    seq: int
    nonce: bytes
    ciphertext_and_tag: bytes


def seal(
    *,
    k_pair: bytes,
    pairing_id: str,
    seq: int,
    direction: Direction,
    event_class: int,
    plaintext: bytes,
) -> bytes:
    """Seal a frame and return the wire bytes (pairing.md §5.4).

    A FRESH 12-byte nonce is drawn from ``os.urandom`` per call — a nonce is
    never reused under one key (the AES-GCM safety requirement). ``seq`` is a
    transport-assigned parameter (per-(pairing, direction) monotonic counter);
    this codec does not own the counter, it only binds the supplied value.

    Wire layout:
        byte 0      : event_class
        bytes 1..8  : seq (8 bytes BE)
        bytes 9..20 : nonce (12 bytes)
        bytes 21..  : ciphertext || tag(16 bytes)
    """
    if len(k_pair) != KEY_LEN:
        raise ValueError(f"k_pair must be {KEY_LEN} bytes, got {len(k_pair)}")
    if not 0 <= int(event_class) <= 0xFF:
        raise ValueError("event_class must be a single byte (0..255)")

    nonce = os.urandom(NONCE_LEN)
    aad = _build_aad(pairing_id, seq, direction, int(event_class))
    # AESGCM.encrypt appends the 16-byte tag to the ciphertext.
    ct_and_tag = AESGCM(k_pair).encrypt(nonce, plaintext, aad)

    header = (
        bytes([int(event_class)])
        + seq.to_bytes(SEQ_LEN, "big")
        + nonce
    )
    return header + ct_and_tag


def parse_frame(frame: bytes) -> Frame:
    """Split a wire frame into its fields WITHOUT decrypting.

    This is the structural parse the relay-equivalent and the opener both use.
    It validates only that the frame is long enough to hold a header plus a
    16-byte tag; it never touches the key.
    """
    if len(frame) < _HEADER_LEN + TAG_LEN:
        raise ValueError("frame too short to contain header + tag")
    event_class = frame[_EVENT_CLASS_OFF]
    seq = int.from_bytes(frame[_SEQ_OFF : _SEQ_OFF + SEQ_LEN], "big")
    nonce = frame[_NONCE_OFF : _NONCE_OFF + NONCE_LEN]
    ct_and_tag = frame[_CT_OFF:]
    return Frame(
        event_class=event_class,
        seq=seq,
        nonce=nonce,
        ciphertext_and_tag=ct_and_tag,
    )


def read_event_class(frame: bytes) -> int:
    """Return byte 0 of a wire frame — the only byte the relay reads to route.

    Mirrors the Hub's ``readEventClass`` (relay/src/types.ts); the relay never
    reads further into a frame (pairing.md §5.10 / ssh-bridge.md §5.1).
    """
    if not frame:
        raise ValueError("empty frame")
    return frame[_EVENT_CLASS_OFF]


def open_frame(
    *,
    k_pair: bytes,
    pairing_id: str,
    direction: Direction,
    frame: bytes,
) -> tuple[int, bytes]:
    """Open a wire frame; return ``(event_class, plaintext)`` or raise.

    The opener rebuilds the AAD from (the ``pairing_id`` it holds, the ``seq``
    parsed from the frame, the ``direction`` it EXPECTS for this leg, and
    ``event_class`` = byte 0). On ANY tag mismatch — tampered ciphertext,
    wrong direction, wrong seq, rewritten event_class — :class:`cryptography
    .exceptions.InvalidTag` propagates and NO plaintext is returned
    (pairing.md §5.4 / §5.14 "drop frame, do not crash").

    ``direction`` is the direction the caller expects to RECEIVE. The sealer's
    direction is mixed into the AAD, so passing the wrong expected direction
    here yields a tag mismatch rather than plaintext.
    """
    if len(k_pair) != KEY_LEN:
        raise ValueError(f"k_pair must be {KEY_LEN} bytes, got {len(k_pair)}")
    parsed = parse_frame(frame)
    aad = _build_aad(pairing_id, parsed.seq, direction, parsed.event_class)
    # AESGCM.decrypt raises InvalidTag on any authentication failure and never
    # returns partial/forged plaintext.
    plaintext = AESGCM(k_pair).decrypt(
        parsed.nonce, parsed.ciphertext_and_tag, aad
    )
    return parsed.event_class, plaintext


# --- internal helpers -------------------------------------------------------


def _no_encryption():
    """Return a ``NoEncryption`` policy for raw private-key serialisation.

    Imported lazily so the module's top-level import surface stays focused on
    the primitives the frame contract uses.
    """
    from cryptography.hazmat.primitives.serialization import NoEncryption

    return NoEncryption()
