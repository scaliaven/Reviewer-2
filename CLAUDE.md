# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

**Reviewer 2** — the free, open, local-first edition. A control surface for Claude Code
sessions: a Mac notch app monitors local + remote-SSH sessions and an iPhone companion
approves/denies permission prompts, end-to-end encrypted over the **LAN** (Wi-Fi).

> **Free vs paid.** This open repo is the **free (Wi-Fi/LAN)** product. The off-LAN
> **paid** tier — reach the Mac across networks via a self-deployed Cloudflare relay
> plus APNs background wake — is the roadmap, and the relay **server** is *not* part of
> this repo. The client-side relay (Hub) code is present but gated off and inert without
> a deployed relay. See [`docs/free-vs-paid.md`](./docs/free-vs-paid.md).

Three sub-projects in one repo, each with its own toolchain:

| Dir | What | Toolchain | Tests |
|---|---|---|---|
| `Sources/`, `Tests/` | Swift package — shared core + Mac app + hook CLI + iOS lib | Swift 5.10, macOS 14 / iOS 17 | `swift test` (243) |
| `remote-bridge/` | Python edge daemon + hook shim for remote hosts | Python 3.11 | `pytest` (126) |
| `site/` | Promotional static site | Astro + Tailwind, Node 20 | `astro check` |

## Commands

All three gates, matching CI (`.github/workflows/ci.yml`):

```bash
swift build && swift test                          # Swift (run from repo root)
cd remote-bridge && ruff check . && pytest -q      # Python
cd site && npm run check && npm run build           # Site
```

Run a single test:

```bash
swift test --filter SessionLedgerTransitionTests        # one Swift test class/case
cd remote-bridge && pytest tests/test_envelope.py -q    # one Python file
```

Dev environment is a conda env (`environment.yml`) pinning Python 3.11 + Node 20, plus the Xcode-provided Swift toolchain (conda does **not** manage Swift):

```bash
conda env create -f environment.yml && conda activate control-tower
cd remote-bridge && pip install -e ".[dev]" && cd ..
```

`site` dev server: `npm run dev` (http://localhost:4321).

## Architecture

Data flows in one direction toward a single authority:

```
agent hook → hook CLI/shim → Unix socket → Mac app (SessionLedger) → iPhone
                                              ↑ relay leg (off-LAN, paid tier) — client only here
```

Five **hard invariants** (README "Hard invariants" / plan.md §2) that constrain every change:

1. **Hooks fail open within 200 ms.** If the Mac listener is unreachable, the agent proceeds with its default. We monitor, never gate. (See `ControlHookMacApp.main` — every error path exits 0 silently.)
2. **Mac is the only source of truth.** iPhone and remote-bridge are leaves; no direct iPhone↔remote paths.
3. **One reducer.** `SessionLedger` in `ControlCore` is the *single* place session state mutates, used identically on Mac and iPhone; UI is a pure projection. It's a pure value type: `(ledger, event, ts) → ledger'`, no clocks, no I/O — the timestamp comes from the envelope.
4. **E2E encryption is non-optional.** The transport sees ciphertext only (plus a routing tag in the first AAD-covered byte). `K_pair` never leaves the Host + Companion Keychains.
5. **Local-first.** LAN pairing works with the internet down.

Key Swift modules in `Sources/ControlCore/`:
- `SessionLedger.swift` — the reducer (invariant #3). Transitions cite `docs/design/protocol.md` §5.4/§5.5 inline.
- `ControlEvent.swift` — the **9-kind** agent-agnostic event vocabulary; agent specifics ride in an opaque `agent_payload` (`JSONValue`). This taxonomy is deliberately distinct from prior-art repos (see clean-room note below).
- `HookEnvelope.swift` / `HookCodec.swift` — NDJSON wire envelope and codec.
- `SessionIdentity.swift` — composite key (host + agent + agent-local-id).

`ControlMac` and `ControlHookMac` are executables; `ControlPhone` is intentionally a **plain library target, not executable** (so `swift build` on macOS doesn't link iOS-only frameworks). iOS-only UI in `ControlPhone` must be wrapped in `#if os(iOS)` / `#if canImport(ActivityKit)`.

`remote-bridge/controlbridge/`: `daemon.py` (long-running edge agent, owns the local Unix socket + relay uplink client), `hook.py` (per-event shim), `envelope.py` (Python mirror of the wire envelope), `installer.sh`.

## Normative docs — read before changing the matching code

`docs/spec/` and `docs/design/` are the **single source of truth** for their domains. Implementation that drifts from them is a bug. If a change is architectural, update the memo in the **same PR**.

- `docs/spec/hooks.md` — Claude Code hook contract, sourced only from public Anthropic docs (cited inline to `code.claude.com`).
- `docs/design/protocol.md` — NDJSON envelope, event vocabulary, session state machine.
- `docs/design/pairing.md` — six-digit-code + X25519/HKDF handshake, transport multiplexer.
- `docs/design/ssh-bridge.md` — remote-host edge architecture.

## Conventions & gotchas

- **Worktree-per-branch.** Don't develop on a branch in the main clone — `git worktree add ../reviewer-2-<slug> <branch>`. Keeps `.build/`, `node_modules/`, `.venv/` from colliding. `main` is protected; all changes via PR.
- **Branches / commits:** `feat/<slug>`, `fix/<slug>`, `docs/<slug>`; Conventional Commits with scope drawn from `mac|phone|core|bridge|docs|ci`.
- **Clean-room project.** This is a from-scratch rewrite, *not* a fork of MioIsland (CC BY-NC 4.0) or open-vibe-island (GPL v3) — license incompatibility is the whole reason. Don't copy code or distinctive identifiers from either; design memos cite where they take *inspiration*. Code that looks too close to either upstream is a defect — file an issue.
- **Duplicated-on-purpose content.** The architecture diagram and comparison table exist in both `README.md` (ASCII) and `site/src/components/` — update both in the same PR; drift is a bug (nothing enforces it yet). On a phase milestone, add `site/src/content/changelog/YYYY-MM-phase-N-slug.mdx` matching `site/src/content/config.ts`.
- **Site deploy:** push to `main` publishes to GitHub Pages via `.github/workflows/deploy-site.yml` (built-in `GITHUB_TOKEN`, no secret). `site.yml` runs check+build on PRs touching `site/**`.
- **Secrets never committed:** `*.p8` (APNs), `.sparkle-keys/`/`*.pem`/`*.key`, per-site X25519/pairing material. Never log plaintext, never store `K_pair`. If a key is committed, treat it as leaked — rotate first (runbook in `CONTRIBUTING.md`), scrub history second.
