"""Envelope codec tests (protocol.md §5.2).

Covers the round-trip invariant, canonical-form stability, structural
validation on decode, and the helper predicates for ULIDs / timestamps.
"""

from __future__ import annotations

import json

import pytest

from controlbridge.envelope import (
    SCHEMA_VERSION,
    Envelope,
    EnvelopeKind,
    decode,
    encode,
    is_iso_timestamp,
    is_ulid,
    new_ulid,
    now_iso,
)


def _sample() -> Envelope:
    return Envelope(
        kind=EnvelopeKind.REQUEST,
        host="alex-mbp",
        payload={
            "kind": "deliver_hook",
            "agent": "claude_code",
            "agent_event": "PreToolUse",
            "session_id": "alex-mbp:claude_code:abc-123",
            "expects_reply": True,
            "deadline_ms": 86_400_000,
            "agent_payload": {"hook_event_name": "PreToolUse", "tool": "Bash"},
        },
    )


def test_envelope_roundtrip() -> None:
    original = _sample()
    line = encode(original)
    assert line.endswith(b"\n")
    decoded = decode(line)
    assert decoded.kind == original.kind
    assert decoded.id == original.id
    assert decoded.ts == original.ts
    assert decoded.host == original.host
    assert decoded.v == original.v
    assert decoded.payload == original.payload
    assert decoded.reply_to is None


def test_encode_is_canonical_under_reencode() -> None:
    """encode(decode(encode(x))) must equal encode(x) byte-for-byte."""
    original = _sample()
    once = encode(original)
    twice = encode(decode(once))
    assert once == twice


def test_encode_emits_single_ndjson_line() -> None:
    line = encode(_sample())
    # exactly one newline, at the end.
    assert line.count(b"\n") == 1
    obj = json.loads(line.decode("utf-8"))
    # Insertion order matters for canonical-form: v, kind, id, ts, host[, reply_to], payload.
    keys = list(obj.keys())
    assert keys[0] == "v"
    assert keys[1] == "kind"
    assert keys[2] == "id"
    assert keys[3] == "ts"
    # Payload keyed by kind discriminator.
    assert "request" in keys


def test_decode_rejects_malformed_json() -> None:
    with pytest.raises(json.JSONDecodeError):
        decode(b"{not json\n")


def test_decode_rejects_non_object() -> None:
    with pytest.raises(ValueError, match="must be a JSON object"):
        decode(b"[1, 2, 3]\n")


def test_decode_rejects_missing_required_fields() -> None:
    raw = json.dumps({"v": 1, "kind": "event", "id": "x"}).encode("utf-8")
    with pytest.raises(ValueError, match="missing required field"):
        decode(raw)


def test_decode_rejects_unknown_kind() -> None:
    raw = json.dumps(
        {"v": 1, "kind": "made_up", "id": "x", "ts": "2026-01-01T00:00:00Z"}
    ).encode("utf-8")
    with pytest.raises(ValueError, match="unknown kind"):
        decode(raw)


def test_decode_rejects_non_int_version() -> None:
    raw = json.dumps(
        {"v": "1", "kind": "event", "id": "x", "ts": "2026-01-01T00:00:00Z", "event": {}}
    ).encode("utf-8")
    with pytest.raises(ValueError, match="must be an integer"):
        decode(raw)


def test_decode_rejects_payload_not_object() -> None:
    raw = json.dumps(
        {"v": 1, "kind": "event", "id": "x", "ts": "2026-01-01T00:00:00Z", "event": "bad"}
    ).encode("utf-8")
    with pytest.raises(ValueError, match="must be an object"):
        decode(raw)


def test_new_ulid_is_well_formed() -> None:
    for _ in range(64):
        assert is_ulid(new_ulid())


def test_now_iso_is_well_formed() -> None:
    assert is_iso_timestamp(now_iso())


def test_is_iso_timestamp_rejects_garbage() -> None:
    assert not is_iso_timestamp("yesterday")
    assert not is_iso_timestamp("2026-01-01")


def test_schema_version_constant() -> None:
    # Bumping this is a wire-breaking change and must be deliberate.
    assert SCHEMA_VERSION == 1


def test_reply_envelope_carries_reply_to() -> None:
    env = Envelope(
        kind=EnvelopeKind.REPLY,
        reply_to="01HZX5RZK53SP9SK20J3XZ7H6S",
        host="alex-mbp",
        payload={"kind": "directive", "agent": "claude_code", "agent_payload": {}},
    )
    decoded = decode(encode(env))
    assert decoded.reply_to == env.reply_to
    assert decoded.kind == EnvelopeKind.REPLY
