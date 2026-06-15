# Scope

What v1 ships and what it deliberately doesn't.

## In v1

- Mac app (macOS 14+) — notch / top-bar UI, local Claude Code session
  monitoring, inline approve / deny.
- iPhone companion (iOS 17+) — paired session list, Live Activity /
  Dynamic Island permission card, lockscreen approve / deny.
- Remote-SSH bridge — Python daemon for Linux and macOS remote hosts,
  with a per-event hook shim that fails open within 200 ms.
- Cloudflare Worker relay (Hub) + Durable Object for off-LAN routing
  and APNs wakeup.
- Local-LAN Bonjour TCP fallback so pairing and approve / deny keep
  working with the internet down.
- End-to-end encryption with six-digit pairing, X25519 + HKDF-SHA256
  key agreement, AES-256-GCM for every transport.
- Claude Code as the only supported agent.
- Apple Watch glance — included in v1 if phase 6 budget permits, else
  the first v1.x increment. Treated as scope-flex, not scope-creep.

## Not in v1

- Other AI coding agents (Codex, Cursor, Gemini, Kimi, etc.). The
  envelope is agent-agnostic by design, but v1 only wires Claude Code.
  Multi-agent is a v1.x conversation.
- Plugin marketplace, theming system, buddy avatars / pets.
- Analytics or telemetry of any kind — see "Hard non-goals" below.
- Windows or Linux clients. Linux is supported as a remote-bridge
  target only; there is no Linux Mac-app equivalent.
- Web client. No browser-based companion in v1 or v1.x.

## Hard non-goals

These are out of scope permanently, not "later":

- Storing plaintext sessions, payloads, or transcripts on the relay.
- A central account system or user database. Pairings are
  device-to-device; the relay holds only ephemeral routing state.
- Gating Claude's behaviour on any network call. The hook shim fails
  open inside its budget. Anything that turns the network into a
  required path for Claude to continue violates the fail-open
  invariant.
- Closed-source dependencies in the cryptographic core (`ControlCore`
  pairing, envelope encryption, key storage). The cryptography must
  remain reviewable.

## How scope changes

Open a PR that updates this file alongside [plan.md](../plan.md) and
the relevant design memo under `docs/design/`. Scope creep without a
memo update is reverted. If a change crosses a hard invariant from
[README.md](../README.md) or a hard non-goal above, it needs an
explicit `[scope]` discussion in the PR before it merges.
