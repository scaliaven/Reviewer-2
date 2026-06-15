# Docs

The map of every documentation file in this repo. Memos under
`docs/design/` and `docs/spec/` are normative — implementation that
drifts from them is a bug, not a difference of opinion.

## Start here

- [README](../README.md) — what control-tower is, hard invariants, quick start.
- [plan.md](../plan.md) — the v1 roadmap, phase by phase.
- [CONTRIBUTING.md](../CONTRIBUTING.md) — branch flow, design-memo rule, secret handling.
- [SECURITY.md](../SECURITY.md) — disclosure policy and hard-invariant security commitment.
- [CLEAN_ROOM_NOTES.md](../CLEAN_ROOM_NOTES.md) — what was inspired by what, and where we depart.
- [SCOPE.md](./SCOPE.md) — explicit in/out of v1.
- [VERIFICATION.md](./VERIFICATION.md) — what "done" looks like per phase.

## Spec

- [hooks.md](./spec/hooks.md) — Claude Code hook payload contract, cited to Anthropic docs.

## Design

- [ssh-bridge.md](./design/ssh-bridge.md) — remote-host architecture.
- [protocol.md](./design/protocol.md) — NDJSON envelope, state machine, transport.
- [pairing.md](./design/pairing.md) — X25519 key agreement, transport routing.

## Guides

User-facing how-tos (operational, not normative):

- [guides/ssh-setup.md](./guides/ssh-setup.md) — connect a remote SSH session over an `ssh -R` tunnel (local-first, works today).

## Per-component

- [Remote bridge (Python daemon)](../remote-bridge/README.md)
- [Site (Astro promo site)](../site/README.md)

The Mac, iPhone, and shared-core targets live under `Sources/` as part
of the root Swift package; they do not have their own READMEs yet.
A separate iPhone subdirectory and Watch target are planned but not in
the tree — see [SCOPE.md](./SCOPE.md) and [plan.md](../plan.md).
