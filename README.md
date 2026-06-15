<div align="center">

# Reviewer 2

**Approve or deny Claude Code from your Mac and iPhone — local sessions and remote SSH ones, end-to-end encrypted.**
**Your AI does the work. You hold the red pen.**

`Apache 2.0` · `macOS 14+` · `iOS 17+` · `gates: Swift 243 · Python 126`

</div>

---

> [!NOTE]
> **On the iPhone app:** I already have a simple, working *private* build of the iPhone companion — but I won't ship it publicly unless there's real interest. I wasn't a full-time developer, and this started mostly to improve my *own* Claude Code experience. So unless there's enough attention / interest / sponsorship, I'm not going to pay Apple's **$99/year** to keep an app on the shelf. **If it ships, the plan is freemium** — a **free Wi-Fi tier** (pair + approve/deny on the same network) and a **paid tier** for off-LAN use — but the off-LAN half isn't working yet (no relay is deployed), so today *neither* tier is shipping ([`docs/free-vs-paid.md`](./docs/free-vs-paid.md)). If you'd use it, **star the repo or [open an issue](https://github.com/scaliaven/Reviewer-2/issues)** — that's the signal. The **Mac app is free, open, and downloadable right now** → [Install](#install-mac).

## What it is

A two-runtime control surface for [Claude Code](https://www.anthropic.com/claude-code):

- A **Mac notch app** that watches every Claude Code session on your laptop *and* every one on a machine you SSH into, and resolves permission prompts with live **Allow / Deny**.
- An **iPhone companion** that surfaces the permission card and lets you approve or deny from your phone (over the LAN today; a lockscreen Live Activity is planned, not built).

End-to-end encrypted (the relay sees ciphertext only). Local-first: LAN pairing works with the internet down.

*The name?* In academia, **Reviewer 2** is the unsparing peer reviewer who scrutinizes every line and rejects what doesn't hold up — here, that's **you**, holding the red pen over your AI's work.

## Why it exists

Two open-source projects each do part of this, under licences that would block ever charging for an iPhone companion:

- [**MioIsland**](https://github.com/MioMioOS/MioIsland) — great Mac notch UI + iPhone companion, but **CC BY-NC 4.0** (no commercial use) and no remote-SSH support.
- [**open-vibe-island**](https://github.com/Octane0411/open-vibe-island) — clean remote-SSH handling, **GPL v3**, no App Store iPhone app.

Reviewer 2 is the union of their best ideas, built **clean-room** from public Anthropic docs under **Apache 2.0** — so a paid *tier* can exist (the companion is planned as free-on-Wi-Fi + paid off-LAN). See [Clean-room](#clean-room).

## Architecture

```
   ┌────────────────────────────────────────────────────────────┐
   │                         iPhone                             │
   │   Live Activity · Permission card · Session list · Pair    │
   └───────────────────────┬────────────────────────────────────┘
                           │ E2E-encrypted NDJSON (AES-256-GCM)
            ┌──────────────┴──────────────┐
   LAN: Bonjour TCP                  WAN: WebSocket via relay
            │                             │  + APNs wakeup
   ┌────────┴─────────────────────────────┴────────┐
   │                  Mac app                       │
   │   Session ledger (single reducer) · Notch UI   │
   └────┬──────────────┬──────────────────┬─────────┘
        │              │                  │
   SessionScanner  LocalHookListener  RemoteBridgeClient
   (JSONL watch)   (Unix socket)      (outbound WS)
                                          │
                                          ▼
                                   ┌─────────────────┐
                                   │  Remote host    │
                                   │  Python daemon  │
                                   │  + hook script  │
                                   └─────────────────┘
```

**Hard invariants** — every change answers to these:

1. **Hooks fail open within 200 ms.** If the Mac is unreachable, Claude proceeds with its default. We monitor; we never gate.
2. **Mac is the only source of truth.** iPhone and remote-bridge are leaves on its session ledger.
3. **One reducer.** `SessionLedger` in `ControlCore`, used identically on Mac and iPhone; UI is a pure projection.
4. **E2E encryption is non-optional.** `K_pair` lives only in the Host + Companion Keychains; the relay never sees it.
5. **Local-first.** LAN pairing works with the internet down.

## Repo

Three sub-projects, one repo:

| Path | What | Stack |
|---|---|---|
| `Sources/`, `Tests/` | shared core + Mac app + hook CLI + iOS lib | Swift |
| `remote-bridge/` | edge daemon + hook shim for remote hosts | Python |
| `site/` | promo site | Astro |

Normative specs live in [`docs/`](./docs): the hook contract (`spec/hooks.md`) and the protocol / pairing / SSH-bridge design memos. Drift from a memo is a bug — update it in the same PR.

## Status

**The local-first core (phases 1–5) is delivered** — it works with the internet down:

- ✅ **Mac** — the notch island app (`Reviewer 2.app`) resolves real Claude prompts with live Allow/Deny, verified end-to-end.
- ✅ **iPhone** — the approve/deny app runs in the iOS 17 simulator over real on-device crypto (X25519/HKDF/AES-GCM, no relay).
- ✅ **LAN** — the Bonjour transport carries the encrypted Mac↔iPhone link (host + companion, RESUME-outbox delta replay, RESET handshake on reconnect), proven over a real loopback socket.
- ✅ **Remote** — remote-SSH sessions reach the Mac over a plain `ssh -R` tunnel, badged SSH, with Mac-side Allow/Deny.
- 🚧 **Off-LAN (phase 6) — client code in, not yet live.** The Mac has a relay (Hub) websocket client leg alongside LAN (`HostHubSocketClient` + `HostLANBridge`, sharing one outbox/seq) and a **Pair over Relay…** flow, gated off by default. But **off-network pairing isn't possible yet**: no relay is deployed, the off-LAN path has never run device-to-device, and even once a relay is stood up it's foreground-only (the app must be open). The relay **server** itself is not part of this open repo — see [`docs/free-vs-paid.md`](./docs/free-vs-paid.md) for the free/paid split.
- ▶ **Remaining (phase 6)** — deploy + validate the relay end-to-end, then APNs silent-push wake so a *backgrounded/locked* iPhone is woken (needs an Apple Developer enrolment + `.p8`). Then phases 7–8: the Live Activity widget and App Store ship.

Claim-by-claim breakdown: [`docs/status.md`](./docs/status.md). The phased plan: [`plan.md`](./plan.md).

## Tiers — free & paid

The **Mac host app is free & open** (Apache 2.0), always — it watches local + remote-SSH sessions and resolves prompts in the notch. The **iPhone companion** is where the split lives, on one axis — **network reach**. This is the *intended* split for when the companion ships; **the off-LAN (paid) half isn't working yet** (see below).

|  | **Free** (Wi-Fi) | **Paid** (full) |
|---|:--:|:--:|
| Pair the iPhone over Wi-Fi, E2E-encrypted | ✅ built | ✅ |
| Approve/deny from the phone on the **same Wi-Fi** | ✅ built | ✅ |
| See remote-SSH sessions on the phone (over LAN) | ✅ built | ✅ |
| Session list · `AskUserQuestion` choices · works internet-down | ✅ built | ✅ |
| **Off-LAN via a self-deployed relay** — phone on cellular | — | planned |
| **Notify-nudge** — free lockscreen buzz when you're away | — | planned |
| **APNs background wake** — one-tap on a locked phone | — | planned |

**Free = same Wi-Fi (built today). Paid = anywhere (roadmap).** The free LAN approve/deny loop is built and proven (real loopback socket + iOS-17 simulator). The **paid off-LAN tier is *not* available** — off-network pairing isn't possible right now (no relay is deployed, it's never run device-to-device, foreground-only even then), and APNs is unbuilt. Remote-SSH monitoring is a *Mac* capability, so the free companion already resolves SSH prompts over the LAN — only doing it from cellular would be paid. Full breakdown + the commit-by-commit grounding: [`docs/free-vs-paid.md`](./docs/free-vs-paid.md).

## Install (Mac)
<a id="install-mac"></a>

The Mac notch app is free and open — an early **v0.1.0** preview (notch island, live Allow/Deny, remote-SSH over `ssh -R`).

**Homebrew** (easiest):

```bash
brew install --cask scaliaven/tap/reviewer-2
```

**Or download the DMG:** grab `Reviewer-2-macOS.dmg` from the [latest release](https://github.com/scaliaven/Reviewer-2/releases/latest), open it, and drag **Reviewer 2** to Applications.

The app is ad-hoc signed (no paid Apple Developer cert yet), so on first launch Gatekeeper will block it. Right-click it → **Open** once, or clear the quarantine flag:

```bash
xattr -dr com.apple.quarantine "/Applications/Reviewer 2.app"
```

**Build it yourself instead:** `scripts/build-island-app.sh` compiles and installs `Reviewer 2.app` locally.

## Quick start (development)

Needs **macOS 14+ / Xcode 16+** (Swift toolchain) and **conda** (Python + Node pinning).

```bash
git clone https://github.com/scaliaven/Reviewer-2.git && cd Reviewer-2
conda env create -f environment.yml && conda activate control-tower
cd remote-bridge && pip install -e ".[dev]" && cd ..

# Every gate (matches CI):
swift build && swift test                          # Swift
cd remote-bridge && ruff check . && pytest -q      # Python
```

Run the Mac app with `scripts/build-island-app.sh` (installs `Reviewer 2.app`); build the iPhone app from `apps/CompanionApp` onto an iOS 17 simulator. A remote host reaches the Mac today over `ssh -R` — see [`docs/guides/ssh-setup.md`](./docs/guides/ssh-setup.md). Branch / commit / worktree conventions are in [`CONTRIBUTING.md`](./CONTRIBUTING.md).

## Comparison

|  | Reviewer 2 | MioIsland | open-vibe-island |
|---|---|---|---|
| Mac notch UI | ✅ (live approve/deny) | ✅ | ✅ |
| iPhone companion | ✅ (app runs · phase 3) | ✅ (paid: Code Light) | not on App Store yet |
| Apple Watch | phase v0.5 | — | ✅ |
| Local Claude Code sessions | ✅ | ✅ | ✅ |
| Remote SSH sessions | ✅ (ssh -R today; relay phase 6) | — | ✅ |
| iPhone approve/deny | ✅ (demo runs · phase 4) | ✅ | partial |
| E2E encryption to relay | ✅ | TLS-only relay | n/a (no relay) |
| Licence | Apache 2.0 | CC BY-NC 4.0 | GPL v3 |
| Self-hostable relay | ✅ | ✅ (configurable) | n/a |

## Clean-room

A from-scratch rewrite, **not a fork** — the prior art is incompatibly licensed (CC BY-NC 4.0 / GPL v3) and we want the option to charge for an iPhone tier under Apache 2.0. To keep the clean room defensible we build only from public Anthropic Claude Code docs, reimplement the wire protocol with our own vocabulary and a 9-kind agent-agnostic event taxonomy, and cite architectural *inspiration* explicitly in the design memos. No code or distinctive identifiers are copied; if you spot something that looks too close to either upstream, that's a defect — open an issue. Audit trail in [`docs/design/`](./docs/design).

## License

[Apache 2.0](./LICENSE) across all source. Apache governs the *source*, not the right to charge for a compiled binary — so the iPhone companion can ship with a **paid tier** on the App Store (its planned free Wi-Fi tier stays free) while the Mac app, the remote bridge, and the relay stay open.

---

<div align="center">

Read the [v1 plan](./plan.md) · the [build status](./docs/status.md) · the [design memos](./docs/design/). Then come help.

</div>
