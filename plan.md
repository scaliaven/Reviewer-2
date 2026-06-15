# v1 plan

This is the v1 implementation plan. Scope, architecture, sequencing, risks.

## 0. Scope

**In v1:**

- Mac app (macOS 14+) — notch / top-bar UI, local Claude Code session monitoring, inline approve/deny, paired-device relay.
- iPhone app (iOS 17+) — paired view of sessions, Live Activity / Dynamic Island, push-notification approve/deny.
- Remote SSH bridge — Python daemon for Linux/macOS remotes. Real-time hook forwarding with approve/deny round-trip.
- Relay server — Cloudflare Worker + Durable Object for off-LAN routing + APNs wakeup.
- Shared Swift package — protocol, state machine, codec, pairing crypto.

**Out of v1:**

- Apple Watch (deferred to v0.5).
- Multi-agent support (Codex, Cursor, Gemini). v1 is Claude Code only — but the event model is generic enough that v1.x can add agents without redesign.
- Plugin marketplace, theming, MioIsland-style buddy pets.
- Telemetry.

## 1. License & commercial posture

Apache 2.0 across all source. Compatible with selling the iOS binary on the App Store. The Mac app, remote bridge, relay, and shared package are all open-sourced under Apache. The iOS target can remain open-source while the binary is sold (many indie apps do this), or be moved closed-source later — Apache permits both.

## 2. Architecture overview

```
   ┌────────────────────────────────────────────────────────────┐
   │                         iPhone                             │
   │   Live Activity · Permission card · Session list · Pair    │
   └───────────────────────┬────────────────────────────────────┘
                           │ E2E-encrypted NDJSON
            ┌──────────────┴──────────────┐
   LAN: Bonjour TCP                  WAN: WebSocket via relay
            │                             │  + APNs wakeup
   ┌────────┴─────────────────────────────┴────────┐
   │                  Mac app                       │
   │  EventRouter (state machine) ─ Transport mux   │
   └────┬──────────────┬──────────────────┬─────────┘
        │              │                  │
   SessionScanner  LocalHookListener  RemoteBridgeClient
   (JSONL watch)   (Unix socket)      (outbound WS)
                                          │
                                   Internet
                                          ▼
                                   ┌─────────────────┐
                                   │  Remote host    │
                                   │  Python daemon  │
                                   │  + hook script  │
                                   └─────────────────┘
```

### Hard invariants

1. Hooks fail open within 200 ms when the listener is unreachable.
2. Mac is the only source of truth. No direct iPhone↔remote paths.
3. One reducer in `ControlCore`, used identically across Mac and iPhone.
4. E2E encryption non-optional. Relay sees ciphertext only.
5. Local-first — LAN pairing works with the internet down.

## 3. Module breakdown

```
control-tower/
├── README.md
├── plan.md
├── docs/
│   ├── spec/
│   │   └── hooks.md                 # Anthropic hook contract (public docs)
│   └── design/
│       ├── ssh-bridge.md            # architectural memo: remote SSH
│       ├── protocol.md              # NDJSON envelope + state machine
│       └── pairing.md               # X25519 handshake + transport routing
├── Package.swift                    # multi-platform Swift package
├── Sources/
│   ├── ControlCore/                 # shared protocol, state machine, codec
│   ├── ControlMac/                  # macOS app
│   ├── ControlPhone/                # iOS app
│   └── ControlHookMac/              # tiny Mac CLI invoked by Claude hooks
├── remote-bridge/                   # Python 3 daemon for remote hosts
│   ├── pyproject.toml
│   └── controlbridge/
│       ├── daemon.py                # outbound WS to user's Mac
│       ├── hook.py                  # hook script
│       └── installer.sh             # curl | sh entry
└── relay/                           # Cloudflare Worker + Durable Object
    ├── wrangler.toml
    └── src/
        ├── worker.ts
        ├── pairRoom.ts              # one DO per Mac↔iPhone pairing
        └── apns.ts                  # APNs JWT signing + push
```

Layout, naming, and granularity are deliberately distinct from prior-art repos.

## 4. Wire protocol (summary)

One envelope, NDJSON over every transport:

```jsonc
{ "v": 1, "id": "uuid", "ts": 1730000000000,
  "src": "mac" | "phone" | "remote",
  "kind": "session.upsert" | "session.event"
        | "permission.request" | "permission.decision"
        | "ping" | "pong" | "pair.hello" | "pair.ack",
  "payload": { ... } }
```

Encrypted wrapper for relay/SSH transport:

```jsonc
{ "v": 1, "n": "<base64 12-byte nonce>", "c": "<base64 AES-GCM ciphertext>" }
```

Session state algebra:

```
.discovered → .active(phase) → .completed | .errored
phase = .idle | .thinking | .runningTool(name) | .awaitingPermission(reqId)
```

Full definition: `docs/design/protocol.md`.

## 5. Pairing

1. Mac generates X25519 keypair + random 6-digit code `C`. Displays code (and QR with the same payload).
2. Mac uploads pubkey + HMAC(C, pubkey) to relay under a short-lived room ID.
3. iPhone scans/enters, fetches pubkey, verifies HMAC, generates its keypair, posts pubkey back.
4. Both compute `K = HKDF-SHA256(X25519(skX, pkY), info="control-tower v1 pair")`.
5. `K` stored in Keychain on both sides. AES-GCM-256 for all subsequent traffic.

Full definition: `docs/design/pairing.md`.

## 6. Transport priority (Mac → iPhone)

1. **Bonjour TCP** if on same LAN (~5 ms).
2. **Persistent WebSocket to relay** if off-LAN (~50–150 ms).
3. **APNs push** as wakeup signal when iPhone WS is dropped. Push payload is encrypted; minimal content (just "wake and pull").

## 7. Phased delivery within v1

Even though v1 is "everything at once", we need internal checkpoints.

**Status — the local-first core (phases 1–5) is delivered.** Mac monitor + live
Allow/Deny, the Bonjour LAN link (host + companion, RESUME-outbox delta replay,
RESET handshake on reconnect), the iPhone approve/deny app, and remote-SSH over
`ssh -R`. It works with the internet down. **One phase remains for off-LAN use —
phase 6, broken out below; phases 7–8 are native polish + ship.**

| Phase | Weeks | Deliverable | Gate | Status |
|---|---|---|---|---|
| 1. Spec + skeleton | 1 | docs/, repo scaffolding, CI, signing setup | Repo builds + lints | ✅ done |
| 2. Mac core | 2–3 | Hook CLI, LocalHookListener, EventRouter, notch UI | Monitor + approve sessions on Mac alone | ✅ done |
| 3. Pairing + LAN | 4–5 | 6-digit pairing, X25519/AES-GCM, Bonjour, iPhone view | Mac→iPhone state sync on same Wi-Fi | ✅ done |
| 4. Permission flow over LAN | 6 | iPhone permission card, approve/deny round-trip | End-to-end approve/deny on Wi-Fi | ✅ done |
| 5. Remote SSH bridge | 7–9 | Python hook shim + the `ssh -R` local-first path | Remote sessions show up + approve/deny works | ✅ done |
| 6. Relay + APNs | 10–12 | CF Worker + DO, APNs signing, encrypted WS routing, iOS push entitlements | Off-LAN approve/deny works | ▶ **remaining** |
| 7. Live Activity / Dynamic Island | 13 | ActivityKit integration | Notch UX feels native on iPhone | planned |
| 8. Hardening + beta | 14–16 | Crash reporting (opt-in), retry/backoff polish, settings, docs, App Store assets | Closed TestFlight beta | planned |

> Loopback caveat (phases 3–4): the LAN leg is proven over a real loopback
> socket and on-device crypto, not yet a two-physical-device run — Bonjour
> *discovery* (mDNS) is environment-dependent and not asserted in CI. The gate
> ("approve/deny on Wi-Fi") is met; a true two-device run is the integration step.

### Remaining phase — phase 6: deploy the relay + wire real push

The only thing between the delivered local-first core and full off-LAN use.
Already in the repo and unit-tested: the Cloudflare Worker + Durable Object
routes, the Python edge's relay-WS uplink framing (RESUME / jittered backoff),
APNs ES256 JWT signing, and ciphertext forwarding under `wrangler dev`. What
remains is integration that needs external credentials and a deployment:

- **Deploy the Worker + DO** to a stable domain — the public relay.
- **Bridge the blocking local hook socket through the deployed relay** — the
  first non-LAN session.
- **Wire real APNs silent-push wakeups** (Apple Developer enrolment, push
  entitlement, `.p8` key) so a backgrounded iPhone is woken for a pending
  approval.

Local-first first: this off-LAN work is deliberately last and is the most likely
to slip to v1.1 — everything before it already runs without it.

## 8. Top risks

1. **APNs ceremony.** Apple Developer paid account, push entitlement, p8 key, JWT-signed pushes. Budget a full day in phase 6.
2. **Live Activity update budget.** ActivityKit caps updates per hour. Coalesce on phase transitions, don't push every transcript chunk.
3. **Remote-bridge `curl | sh` trust.** Sign the installer, document hash verification, publish on a stable domain, offer a manual install via `git clone`.
4. **Permission timeout while phone is idle.** Configurable per-session timeout with sane default; fail open at cap; consider critical-alert entitlement for "decision needed" pushes.
5. **Reconnect state drift.** Every transport carries a per-session sequence number; iPhone-on-reconnect requests `since=N` snapshot from Mac.
6. **Clean-room contamination.** Architectural memos cite open-vibe-island where they take inspiration. Implementation works from the memos + Anthropic docs + standard patterns, not from source. License review before App Store submission.

## 9. Open items before phase 1 ships

- Real product name + GitHub org/handle.
- Apple Developer Program enrolment ($99/yr).
- Cloudflare account for relay.
- A domain for the relay endpoint + remote-bridge installer URL.
- iPhone pricing model (one-time / subscription / freemium).
