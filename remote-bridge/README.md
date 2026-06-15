# control-tower-edge — remote-host bridge (Python)

This is the Python edge agent that runs on remote hosts the user
reaches over SSH. It accepts hook payloads from Claude Code session
shims, signs and encrypts them, and pushes them outbound over a
persistent WebSocket to the Mac through the relay. It is the only
control-tower component that lives outside the user's Mac and iPhone.

## Architecture in five lines

See [`../docs/design/ssh-bridge.md`](../docs/design/ssh-bridge.md) for
the full memo. Sketch:

```
claude code hook shim  ─stdin─►  local daemon (asyncio + websockets)
                                     │
                                     ▼
                               outbound WS to relay (E2E)
                                     │
                                     ▼
                               Mac (paired)
```

## Two processes, one tarball

Per the design memo (`../docs/design/ssh-bridge.md` §5.2), the remote
side is split deliberately:

- **`control-tower-edge`** — a long-running daemon (one per remote
  host). Owns the local Unix domain socket the hook shim talks to, holds
  the site key, and (in phase 2) maintains the persistent outbound
  WebSocket uplink to the relay.
- **`control-tower-hook`** — a tiny per-event shim invoked by the agent
  (e.g. Claude Code) for every hook event. Reads stdin, writes one
  NDJSON envelope to the edge daemon's local socket, and either exits
  (fire-and-forget) or blocks for a directive (permission round-trip).
  Never raises to the agent — see the fail-open contract in §3.1 / §5.5.

## Canonical spec

The wire shape lives in [`../docs/design/protocol.md`](../docs/design/protocol.md)
§5.2; the remote-host topology, install model, pairing, and failure
budgets live in [`../docs/design/ssh-bridge.md`](../docs/design/ssh-bridge.md).
If this README and either memo disagree, the memo wins.

## Phase 1 status

- [x] NDJSON envelope codec (`controlbridge.envelope`, including a
      self-contained ULID generator).
- [x] Hook shim — full structure: stdin parse, enrichment, envelope
      build, connect, send, optional block for reply, fail-open.
- [x] Edge daemon — local Unix-socket loopback. Greets, reads one
      request, returns a stub `noop` directive. End-to-end testable
      against the hook shim today.
- [x] Installer skeleton for launchd / systemd --user / nohup, no
      root, no `sshd_config` edits.
- [x] Crypto frame foundation (`controlbridge.crypto`): X25519 +
      HKDF-SHA256 → `K_pair`, fingerprint, and AES-256-GCM frame
      seal/open, byte-compatible with the Swift `FrameCodec`. See
      §5.4 and `../docs/design/pairing.md` §5.3–§5.4 / §5.11.
- [ ] Relay-side uplink (WebSocket, encrypted frames). **Phase 2.**
- [ ] Pairing wire flow (claim the code, exchange pubkeys, persist the
      site key + bearer token). **Phase 2** — `control-tower-edge pair
      <code>` exits nonzero with a pointer to the design memo.
- [ ] Signed-tarball install flow. **Phase 3.**

Track progress in [`../plan.md`](../plan.md) phase 7.

## Dependencies

- `cryptography` (>=43) — X25519 handshake, HKDF-SHA256 key derivation,
  and AES-256-GCM frame seal/open (`controlbridge.crypto`). See
  `../docs/design/ssh-bridge.md` §5.4 and `../docs/design/pairing.md`
  §5.3–§5.4.
- `websockets` (>=13) — outbound WS uplink to the relay (phase 2).
- `asyncio` — stdlib only; no third-party event loop.

Both PyPI packages ship prebuilt manylinux / macOS wheels, so installing
on a remote host needs no C compiler and no Rust toolchain — this
preserves the no-native-build goal in `../docs/design/ssh-bridge.md`
§5.2. No third-party HTTP client.

## Install and pair

Per `../docs/design/ssh-bridge.md` §5.3, install is a single
self-contained, per-user, no-root command:

```sh
curl https://install.control-tower.example/edge.sh | sh
```

The script fetches a versioned, signed tarball, verifies it against a
hash baked into the script itself, unpacks to
`~/.control-tower/edge/<version>/`, and registers a launchd plist or
systemd user unit. It does **not** write to `/etc`, require root, or
touch `sshd_config`.

Installation alone does not trust the remote. Pairing is a separate,
user-mediated step (`../docs/design/ssh-bridge.md` §5.4 /
`../docs/design/pairing.md` §5.2): the Mac shows a one-time code, and on
the remote you run

```sh
control-tower-edge pair <pairing-code>
```

which exchanges X25519 public keys with the Mac and derives the shared
`K_pair` so every later frame is end-to-end encrypted (the relay sees
only ciphertext).

## Hard rules

- **The hook shim fails open within 200 ms** even if the daemon is
  down. See the global invariants in [`../README.md`](../README.md).
- **The daemon never blocks on the network when handling a hook.**
  Hook handling and uplink are decoupled; a stalled relay must not
  stall the agent.

## Local dev

The canonical environment is the project's conda env (see
[`../CONTRIBUTING.md`](../CONTRIBUTING.md) for the one-time setup):

```sh
cd remote-bridge
conda activate control-tower
pytest
```

The package targets Python 3.9+. Its only runtime dependencies are
`cryptography` and `websockets` (both prebuilt-wheel; see Dependencies
above).
