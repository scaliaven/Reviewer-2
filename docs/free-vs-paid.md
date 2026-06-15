# Free vs Paid — the intended tier split

**Status:** product positioning — **non-normative and forward-looking**. Decided
2026-06-11. The split is a single axis — **network reach**. This describes the
*planned* tiers for when the iPhone companion ships; it is **not** a description of
a shipping product.

> ### What actually works today — read this before the table
>
> - The **iPhone companion is not publicly shipped.** There is a working *private*
>   build, gated on interest (see the README note); there is no App Store app yet.
> - The **free Wi-Fi (LAN) approve/deny loop is built and proven** — over a real
>   loopback socket and on the iOS-17 simulator, running the real on-device crypto
>   ([`status.md`](./status.md) Stage 2). A *two-physical-device* LAN run is still
>   deferred (mDNS discovery is environment-dependent and not asserted in CI).
> - The **paid off-LAN tier is NOT available, and off-network pairing is not
>   possible right now.** The relay code exists and runs **only under `wrangler
>   dev`** (a local emulator) — **no relay is deployed**, no off-LAN session has
>   ever run device-to-device, and even once you self-deploy a relay the link is
>   **foreground-only** (the app must be open). **APNs background wake is unbuilt.**
>   ([`status.md`](./status.md) Stage 4 is explicitly *remaining*.)
>
> Read the **Free** column as "the loop that's built today" and the **Paid** column
> as "the roadmap." A Paid mark is **not** "you can buy this now."

## TL;DR (the intended split)

- **Mac host app — free & open** (Apache 2.0), always. Watches local **and**
  remote-SSH Claude Code sessions, resolves prompts in the notch with live
  Allow / Deny, and hosts the end-to-end-encrypted link.
- **iPhone companion — Free (Wi-Fi):** pair over the LAN, then approve/deny
  **every** session the Mac is watching — on the same Wi-Fi, E2E-encrypted,
  working with the internet down. *(This is the built, proven loop.)*
- **iPhone companion — Paid ("full"):** everything in Free, **anywhere** — off-LAN
  via a self-deployed Cloudflare relay, a free lockscreen *nudge* when you're away,
  and APNs background wake. ***All of this is planned, not yet available*** (see the
  status note above).

> **One line:** Free = same Wi-Fi (built today). Paid = anywhere (roadmap).

## The boundary

| Capability | **Free** (Wi-Fi) | **Paid** (full) |
|---|:--:|:--:|
| Mac notch app — local + remote-SSH monitoring, live Allow/Deny | free & open | free & open |
| Pair the iPhone over Wi-Fi (Bonjour), E2E-encrypted | ✅ built | ✅ |
| Approve/deny from the phone on the **same Wi-Fi** | ✅ built | ✅ |
| See remote-SSH sessions on the phone (over LAN) | ✅ built | ✅ |
| Full session list · `AskUserQuestion` choices · approval detail | ✅ built | ✅ |
| Works with the internet down (local-first) | ✅ built | ✅ |
| RESUME/RESET delta replay on reconnect | ✅ built | ✅ |
| **Off-LAN via a self-deployed Cloudflare relay** — phone on cellular | — | planned¹ |
| **Notify-nudge** — free lockscreen buzz when the phone is off-LAN | — | planned¹ |
| **APNs background wake** — one-tap on a locked/pocketed phone | — | planned² |

¹ The relay + nudge code is written and unit-tested, but **off-network pairing
isn't working**: it needs a relay you deploy yourself, has never run off-LAN
device-to-device, and is foreground-only even then.
² APNs background wake is **unbuilt**.

The paywall is one question — **does the phone need to reach the Mac across
networks?** — not a grab-bag of feature flags. That maps onto the codebase's own
seam:

- **Local-first (invariant #5) is the free floor.** LAN/Bonjour pairing is
  *relay-free* (`4d197a5`) and keeps working with the internet down. This is the
  part that exists today.
- **Off-LAN is the (planned) paid ceiling.** The Hub relay leg (`773eb9b`,
  `9547ec7`, `098a7ba`), the notify-nudge wake (`426fad7` + the wire-in on this
  branch), and APNs are the "reach anywhere" features — coded to varying degrees,
  but **not yet a working off-network capability** (see the status note).

**Remote-SSH monitoring is *not* paywalled.** It's a Mac-host capability
(`08a75d0`, `77f8b7a`, `a6da35f`), so the **free** companion already sees and
resolves SSH-session prompts — over the LAN. Doing it from *cellular* would be paid,
because that is off-LAN (and that off-LAN path is still on the roadmap).

## What the free "Wi-Fi-only" companion is, by commit

The free tier is the local-first core that landed across phases 3–5 — every piece
that needs no Cloudflare account and no Apple Developer enrolment, and the part
that is actually built and proven:

| Commit | What it contributes to the free tier |
|---|---|
| `7003b73` | Pairing crypto + transport foundation (X25519 / HKDF / AES-256-GCM) |
| `fad88c6` | The runnable iPhone approve/deny app |
| `e6a29e0` | iPhone companion transport + approval detail |
| `463f18f` | Bonjour **LAN host** transport — serve the paired iPhone over the LAN |
| `4d197a5` | **Relay-free LAN pairing** (the six-digit handshake over Bonjour) |
| `f94df6e` | RESUME outbox + RESET handshake for a clean LAN reconnect |
| `3e4272f`, `e10ec39` | `AskUserQuestion` → read-only choices on the phone |

Mac-side capabilities (`961e86f`, `c641d05`, `6b6618c`, `08a75d0`, `77f8b7a`,
`a6da35f`, `4b32e29`) stay free & open regardless of companion tier — they are the
host the free *and* paid companion connect to.

The paid tier *will* add the off-LAN commits: `773eb9b` (Mac Hub relay leg),
`9547ec7` (pair over relay), `098a7ba` (free-tier relay deploy config), `426fad7` +
[notify-nudge](./design/notify-nudge.md), and the unbuilt APNs wake — **once they're
deployed and validated off-network**, which hasn't happened.

## Verification — the free build pulls in no paid features

This isn't a marketing promise; it's how the code is wired. The off-LAN paths are
**inert unless explicitly turned on**, so a Wi-Fi-only build is honestly
Wi-Fi-only (and, conversely, the off-LAN paths simply don't run today):

- **The relay/Hub leg is dark unless a relay URL is set.** A LAN pairing persists
  an empty `hubURL`; `HostLANBridge` then never constructs a Hub transport and
  never dials the relay — this is invariant #5's enforcement point
  (`AppController.resolveHubURL` / `startLANHost`, `HostLANBridge.hubFactory`).
  Since no relay is deployed, there is nothing to dial anyway.
- **Notify-nudge is off by default.** No `NudgeConfig` ⇒ `.disabled` ⇒ a nil
  coordinator ⇒ no POST ever fires ([notify-nudge.md](./design/notify-nudge.md) §6).
- **APNs can't fire** — it's unbuilt, and would need a deployed relay **and** an
  Apple `.p8` key.
- **No kill-switch is needed to keep the free tier honest** — the *absence* of paid
  infrastructure already keeps those paths off. The remaining product work (for
  when off-LAN actually ships) is to hide the upsell affordances ("Pair over
  Relay…", the notify-nudge Settings section) in a free build.

## Why split at all

The licence already makes it possible: **Apache 2.0 governs the *source*, not the
right to charge for a compiled binary**, so the iPhone companion can ship paid on
the App Store while the Mac app, the remote bridge, and the relay stay open
(README "License"). A free Wi-Fi tier lets anyone try the whole approve-from-my-phone
loop on their home network at no cost; the paid tier would fund the Apple Developer
membership ($99/yr) and the relay that make it work from anywhere. It is the classic
open-core / freemium shape — but note the paid (off-LAN) half is still on the roadmap.

## Open questions

1. **Pricing** — one-time vs subscription; and whether the free tier caps paired
   devices (current decision: **no cap**, full on LAN).
2. **Notify-nudge placement** — stays paid (off-LAN reach), even though it runs on
   *free* infra (ntfy, no Apple/Cloudflare). Revisit if a free off-LAN "taste"
   proves a better funnel.
3. **Trial mechanics** for the paid tier (time-limited Pro, or a few free off-LAN
   sessions).
4. **Shipping the off-LAN tier at all** depends on first deploying + validating the
   relay end-to-end and building APNs — none of which exists yet ([`status.md`](./status.md)
   Stage 4).
