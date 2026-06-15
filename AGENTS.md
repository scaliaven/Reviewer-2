# AGENTS.md

## Start Here (High signal only)
- This repo is one product split across 4 subprojects with separate toolchains: Swift (`Sources/`, `Tests/`), Python (`remote-bridge/`), Cloudflare Worker TS (`relay/`), and Astro site (`site/`).
- `CLAUDE.md` in this repo is authoritative for agent workflow; ignore the parent workspace's `CLAUDE.md`.
- Design/spec docs under `docs/spec/` and `docs/design/` are normative for protocol/architecture; if behavior changes, update the matching memo in the same PR.

## Non-obvious Invariants You Must Preserve
- Hooks must fail open quickly: `ControlHookMac` swallows errors and exits 0 on all failure paths.
- Mac is source of truth (`SessionLedger` reducer in `ControlCore`); iPhone and remote bridge are leaves.
- Relay must remain ciphertext-only; never add plaintext logging or key handling.
- `ControlPhone` is intentionally a **library target** (not executable). Keep iOS-only code behind `#if os(iOS)` / `#if canImport(ActivityKit)` so macOS `swift build` stays green.

## Canonical Commands
- Full local gates (matches intended project checks):
  - `swift build && swift test`
  - `cd remote-bridge && ruff check . && pytest -q`
  - `cd relay && npx tsc --noEmit && npx vitest run`
  - `cd site && npm run check && npm run build`
- CI reality (from `.github/workflows/ci.yml`):
  - Swift: build + test
  - Python: `pip install -e ".[dev]"`, ruff, pytest (if `tests/` exists)
  - Relay: **typecheck only** (`npx tsc --noEmit`)
- Site has separate workflow (`.github/workflows/site.yml`): `npm ci`, `npm run check`, `npm run build`.

## Focused Verification Shortcuts
- One Swift suite/case: `swift test --filter SessionLedgerTransitionTests`
- One Python file: `cd remote-bridge && pytest tests/test_envelope.py -q`
- One relay test file: `cd relay && npx vitest run test/pair-room.test.ts`

## Toolchain / Environment Quirks
- Recommended env is conda (`environment.yml`): Python 3.11 + Node 20 + ruff + pytest. Swift/Xcode is separate.
- `relay/` uses npm as canonical PM; use `npm install` (CI does not use bun).
- `site/` has `package-lock.json` and uses `npm ci` in CI; `relay/` currently has no committed lockfile and CI uses `npm install --no-audit --no-fund`.
- Local relay dev: `cd relay && npx wrangler dev` (no Cloudflare account needed for local emulation).

## Entry Points Worth Knowing
- Mac monitor CLI: `Sources/ControlMac/ControlMacApp.swift`
- Hook CLI (Claude hook command): `Sources/ControlHookMac/ControlHookMacApp.swift`
- Shared reducer and protocol core: `Sources/ControlCore/`
- Remote edge daemon + shim: `remote-bridge/controlbridge/daemon.py`, `remote-bridge/controlbridge/hook.py`
- Relay worker + Durable Object: `relay/src/worker.ts`, `relay/src/pairRoom.ts`

## Repo-specific Workflow Conventions
- Prefer worktree-per-branch for non-trivial work (`CONTRIBUTING.md`).
- Branch naming: `feat/<slug>`, `fix/<slug>`, `docs/<slug>`.
- Conventional commits with scopes: `mac|phone|core|bridge|relay|docs|ci`.
- Clean-room constraint: do not copy code/identifiers from MioIsland or open-vibe-island.

## Content Coupling That Is Easy to Miss
- Architecture diagram and comparison table are intentionally duplicated in root `README.md` and `site/src/components/`; update both in the same PR.
- On phase milestones, add `site/src/content/changelog/YYYY-MM-phase-N-slug.mdx` matching `site/src/content/config.ts`.

## Secrets / Safety
- Never commit APNs keys (`*.p8`), Sparkle keys (`.sparkle-keys/`, `*.pem`, `*.key`), `relay/.dev.vars`, or pairing/key material.
- If a secret leaks, rotate first; history rewrite is secondary.
