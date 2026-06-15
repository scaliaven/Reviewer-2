# Build status

The detailed, claim-by-claim record of what runs today versus what is still
scaffolded. The [README](../README.md) keeps only the summary; this file is the
long form. The roadmap and gates live in [`plan.md`](../plan.md).

> **Grounding rule.** Every ✅ below is something that runs and is unit-tested or
> has been run by hand end-to-end (noted as such). 🚧 is scaffolded /
> integration-deferred — typed and unit-tested in isolation, but not yet wired
> to real devices, networking, or a deployed relay. Don't promote a 🚧 to ✅
> without the corresponding run.

Gates, all green: **Swift 214 · Python 126 · relay 76**.

The eight `plan.md` phases, regrouped into stages. The local-first core
(phases 1–5) is delivered; one phase remains for off-LAN use.

---

## Stage 1 — Foundation · done

Phase 1 (spec + scaffolding) plus the cross-cutting crypto/transport spine,
which was built ahead of the per-phase device/UI integration because phases 3–6
all depend on it.

- ✅ Anthropic Claude Code hook contract documented from public sources
  (`docs/spec/hooks.md`), three architectural design memos (SSH bridge,
  protocol, pairing), CI green on `macos-15` + `ubuntu-24.04`.
- ✅ E2E frame codec — X25519 → HKDF-SHA256 → AES-256-GCM — in Swift *and*
  Python, proven byte-compatible by a shared cross-runtime known-answer test
  (same `K_pair`, fingerprint, AAD, wire layout).
- ✅ `SessionLedger` — the single reducer (invariant #3), `(ledger, event, ts) →
  ledger'`, used identically on Mac and iPhone.
- ✅ Pairing handshake clients (Host + Companion roles) over an injectable
  transport; transport selection (LAN → Hub → APNs) + 4-byte length-prefix LAN
  framing.

## Stage 2 — The local loop · done

Plan phases 2–4: Mac core, LAN pairing, iPhone approve/deny. The local-first
product.

**Mac core (phase 2) — a runnable monitor.**

- ✅ Unix-socket hook listener: the hook CLI (`ControlHookMac`) connects within
  the 200 ms budget, the listener greets, reads the request, replies —
  fail-open on every path.
- ✅ Hook → `ControlEvent` mapper (`SessionStart` / `PreToolUse` /
  `PermissionRequest` / `Stop` / … → the 9-kind vocabulary) feeding the live
  ledger, projected to a terminal session view. `PermissionRequest` directives
  are shaped into Claude's exact stdout.
- ✅ A **notch island GUI** (`Reviewer 2.app`, `Sources/ControlIsland`): the
  same listener + reducer in a SwiftUI pill under the notch — live **Allow/Deny**
  (a decision broker parks the hook until you tap, fail-open on timeout), a
  menu-bar **Ask ↔ Monitor-only** toggle, attention pulse + sound, an **SSH**
  badge on remote sessions, an expandable **"what you're approving"** command /
  diff / file on each approval, and a **Settings** window (⌘,) with selectable
  menu-bar **icon styles**. Build with `scripts/build-island-app.sh`; package a
  DMG with `scripts/build-island-dmg.sh`.
- ✅ Verified by running it: real Claude session → `PermissionRequest` surfaced
  in the monitor → approved on the Mac → the command ran.
- 🚧 Deferred: the JSONL transcript watcher.

**iPhone approve/deny (phases 3–4) — a runnable app.**

- ✅ `FrameLink` — the seal/ingest round-trip engine (in `ControlCore`, shared
  by Mac + iPhone): an Allow/Deny tap mints a `ControlEvent`, seals it
  Companion→Host, the Host's ledger advances; inbound Host frames replicate into
  the mirror through the one reducer. Replay / tamper / wrong-direction frames
  are dropped with no plaintext.
- ✅ A SwiftUI companion (pairing → session list → approval & choice cards with
  Allow once / Allow always / Deny, each expandable to the full **"what you're
  approving"** detail) driven by an `@Observable` model over a **demo loopback**
  that runs the *real* X25519/HKDF/AES-GCM crypto on-device, no relay — so the
  full round-trip is demonstrable in the simulator.
- ✅ Built against the iOS 17 SDK and **run on the simulator** via the
  `apps/CompanionApp` Xcode target.
- ✅ Hub path wired in app code: Companion-side `/pair/claim` + `/pair/confirm`,
  websocket connect to `/room/:room_id/socket`, sealed decision-frame send +
  inbound ingest.
- ✅ **Bonjour LAN transport** — the encrypted Mac↔iPhone link over the local
  link: the Host's `NWListener` advertiser (`ControlCore/Mac/LANSocketServer` +
  `HostLANBridge`) and the Companion's `NWBrowser` client, byte-identical
  `FrameStream` framing. Reconnect is handled by a **per-seq Host outbox** —
  a RESUME(since=N) replays exactly the missed delta, falling back to a full
  snapshot for a fresh phone or an evicted gap — plus a **RESET handshake** so a
  companion that outlived a Host restart re-bases instead of dropping every
  fresh-seq frame. Proven over a real loopback socket (5 socket tests).
- 🚧 Deferred: a two-physical-device run (Bonjour *discovery* / mDNS is
  environment-dependent, not asserted in CI), simulator/device verification of
  the live Hub path, and the JSONL transcript watcher.

## Stage 3 — Remote sessions · done

Plan phase 5: the remote-SSH bridge. With this, the local-first core is
complete — it works with the internet down.

- ✅ A `hookmap` adapter (the Python mirror of `ControlCore/Mac`) turns a remote
  agent's hook into a `ControlEvent`; `FrameForwarder` seals it to the Mac and
  opens the Mac's `approval_resolved` back — byte-compatible with the Swift
  `FrameLink`, proven both by a cross-runtime vector (Python seals → Swift opens)
  and an in-process loop test.
- ✅ A **local-first SSH path that runs today** (no relay): forward the Mac's
  hook socket over `ssh -R` and a remote Claude session appears in the island,
  badged `SSH`, with Mac-side Allow/Deny — see
  [`docs/guides/ssh-setup.md`](./guides/ssh-setup.md).

## Stage 4 — Deploy the relay + real push · remaining

Plan phase 6: the one remaining phase, for off-LAN use. The pieces are written
and unit-tested; what's left is a deployment plus external credentials.

- ✅ Relay routes (pubkey poll, token refresh/revoke, APNs invalid-token
  handling), APNs ES256 JWT signing, and the Python edge's relay-WS uplink
  framing (RESUME / jittered backoff) are in; ciphertext forwarding runs under
  `wrangler dev`.
- 🚧 Remaining: deploy the Worker + DO to a stable domain; bridge the blocking
  local hook socket through the deployed relay (the first non-LAN session); and
  wire real APNs silent-push wakeups (Apple Developer enrolment, push
  entitlement, `.p8` key).

## Stage 5 — Native + ship · planned

Plan phases 7–8.

- 🚧 Lock-screen Live Activity / Dynamic Island (ActivityKit types exist,
  compile-guarded; the widget extension target does not).
- 🚧 Hardening: failure modes, telemetry counters, performance budgets,
  accessibility, settings polish.
- 🚧 Closed TestFlight beta; bug-bash; cut v0.1. Needs Apple Developer
  enrolment, provisioning, and App Store signing.
