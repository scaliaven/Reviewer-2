"""NDJSON envelope codec for Control Tower.

Implements the wire shape defined in ``docs/design/protocol.md`` §5.2: a
single-line JSON object with the required envelope frame
(``v``, ``kind``, ``id``, ``ts``, ``host``) plus a per-``kind`` typed
payload. Phase 1 surface: build, encode, decode, and a self-contained
ULID generator so we do not pull in any third-party dependency.

The wire layer is deliberately opaque to ``agent_payload`` contents —
adapters own the per-agent struct shape (see protocol.md §5.2,
"agent_payload blob is intentionally opaque to the wire layer").
"""

from __future__ import annotations

import json
import os
import re
import secrets
import time
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from enum import Enum
from typing import Any

# Current envelope schema version. Bumped only on breaking envelope-frame
# changes (per protocol.md §5.2 / §6 versioning policy).
SCHEMA_VERSION = 1


class EnvelopeKind(str, Enum):
    """Discriminator values for the envelope ``kind`` field (protocol.md §5.2)."""

    GREETING = "greeting"
    EVENT = "event"
    REQUEST = "request"
    REPLY = "reply"


# Crockford base32 alphabet, per the ULID spec.
_CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
_ULID_RE = re.compile(r"^[0-9A-HJKMNP-TV-Z]{26}$")
# RFC 3339 (subset): the shape we emit and accept on the wire.
_ISO_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$",
)


def now_iso() -> str:
    """Return the current UTC time as RFC 3339 with millisecond precision."""
    now = datetime.now(timezone.utc)
    # ``isoformat`` would give microseconds; trim to milliseconds + ``Z`` suffix
    # to match the protocol.md §5.2 example timestamps.
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


def new_ulid() -> str:
    """Return a fresh ULID.

    26-character Crockford-base32 string: 48-bit ms timestamp + 80-bit
    cryptographic randomness. Self-contained — no external dependency.
    """
    ms = int(time.time() * 1000) & ((1 << 48) - 1)
    rand = secrets.randbits(80)
    value = (ms << 80) | rand
    out = []
    for _ in range(26):
        out.append(_CROCKFORD[value & 0x1F])
        value >>= 5
    return "".join(reversed(out))


def is_ulid(value: str) -> bool:
    """Return ``True`` if ``value`` is a syntactically-valid Crockford ULID."""
    return bool(_ULID_RE.match(value))


def is_iso_timestamp(value: str) -> bool:
    """Return ``True`` if ``value`` matches the RFC 3339 subset we emit."""
    return bool(_ISO_RE.match(value))


@dataclass
class Envelope:
    """A Control Tower NDJSON envelope (protocol.md §5.2).

    ``payload`` carries the kind-specific object (``greeting``, ``event``,
    ``request``, or ``reply``). The codec serialises it under a key whose
    name matches ``kind`` so the wire shape stays trivially switchable in
    a single line of parser code.
    """

    kind: EnvelopeKind
    payload: dict[str, Any] = field(default_factory=dict)
    v: int = SCHEMA_VERSION
    id: str = field(default_factory=new_ulid)
    ts: str = field(default_factory=now_iso)
    host: str | None = None
    reply_to: str | None = None


def encode(env: Envelope) -> bytes:
    """Serialise an envelope to a single NDJSON line (UTF-8, trailing ``\\n``).

    The dict insertion order — ``v``, ``kind``, ``id``, ``ts``, optional
    ``host`` / ``reply_to``, then the kind-keyed payload — is canonical so
    that ``encode(decode(encode(x))) == encode(x)`` holds byte-for-byte.
    """
    kind = env.kind.value if isinstance(env.kind, EnvelopeKind) else env.kind
    body: dict[str, Any] = {
        "v": env.v,
        "kind": kind,
        "id": env.id,
        "ts": env.ts,
    }
    if env.host is not None:
        body["host"] = env.host
    if env.reply_to is not None:
        body["reply_to"] = env.reply_to
    # The payload is keyed under the variant name (greeting/event/request/reply).
    body[kind] = env.payload
    line = json.dumps(body, separators=(",", ":"), ensure_ascii=False)
    return (line + "\n").encode("utf-8")


def decode(line: bytes) -> Envelope:
    """Parse one NDJSON line into an :class:`Envelope`. Strict on required fields.

    Raises ``ValueError`` (or a subclass — ``json.JSONDecodeError``) for any
    malformed input. Callers (the hook shim, the daemon) catch this and
    fail open; we do not silently coerce.
    """
    text = line.decode("utf-8").rstrip("\n")
    obj = json.loads(text)
    if not isinstance(obj, dict):
        raise ValueError("envelope must be a JSON object")
    for key in ("v", "kind", "id", "ts"):
        if key not in obj:
            raise ValueError(f"envelope missing required field: {key}")
    v = obj["v"]
    if not isinstance(v, int) or isinstance(v, bool):
        raise ValueError("envelope 'v' must be an integer")
    try:
        kind = EnvelopeKind(obj["kind"])
    except ValueError as e:
        raise ValueError(f"envelope has unknown kind: {obj['kind']!r}") from e
    payload = obj.get(kind.value, {})
    if not isinstance(payload, dict):
        raise ValueError(f"envelope payload under '{kind.value}' must be an object")
    env_id = obj["id"]
    if not isinstance(env_id, str):
        raise ValueError("envelope 'id' must be a string")
    ts = obj["ts"]
    if not isinstance(ts, str):
        raise ValueError("envelope 'ts' must be a string")
    return Envelope(
        v=v,
        kind=kind,
        id=env_id,
        ts=ts,
        host=obj.get("host"),
        reply_to=obj.get("reply_to"),
        payload=payload,
    )


def as_dict(env: Envelope) -> dict[str, Any]:
    """Return a plain-dict view of the envelope (for tests / logging)."""
    d = asdict(env)
    d["kind"] = env.kind.value if isinstance(env.kind, EnvelopeKind) else env.kind
    return d


def default_host() -> str:
    """Return a best-effort stable host identifier for outbound envelopes.

    ``host`` is documented as "optional but recommended for relay traffic"
    in protocol.md §5.2. We seed it from the kernel hostname; the daemon
    may override once the relay-authenticated identity is known.
    """
    return os.uname().nodename if hasattr(os, "uname") else "unknown-host"
