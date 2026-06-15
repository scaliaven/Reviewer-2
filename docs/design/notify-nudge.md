# Notify-nudge — a free, notification-only wake alternative to APNs

**Status:** implemented, off by default. Carries no prompt content. Module home:
`Sources/ControlCore/Mac/` (macOS-only).
**Gates:** `swift test` green incl. `NudgeTests` (coordinator policy + bridge
wire-in + config).

> This memo introduces a fourth transport tier alongside the three in
> [`pairing.md`](./pairing.md) §5.5 (LAN, Hub websocket, APNs wake). It is a
> *wake the user* channel, not a *wake the app* channel — the $0 sibling of APNs
> path 3. It is now **wired into** `HostLANBridge` (§4) and exposed in the Mac
> Settings window (§6), but stays **off by default** — no config, no nudge.

## 1. Motivation

control-tower ("Reviewer 2") reaches a remote/locked user about a blocked Claude
session in two ways today:

1. **Live LAN / Hub websocket.** If the iPhone companion holds a live connection
   (Bonjour LAN via `HostLANBridge`, or the Hub websocket — `pairing.md` §5.5
   paths 1–2), the approval card appears in-app immediately. No nudge needed.
2. **APNs silent push (paid).** When the companion holds *no* live connection
   (backgrounded, locked, rebooted), the only path that can wake the **app
   itself** for one-tap, in-place approval is the relay's "path 3": Host `POST
   /room/:id/wake` → Worker → `PairRoom` DO → ES256-signed APNs push
   (`relay/src/pairRoom.ts`, `relay/src/apns.ts`; `pairing.md` §5.5 path 3).

Path 2 has two costs:

- **The $99 gap.** A background/alert APNs push needs an Apple Developer
  membership ($99/yr) + a `.p8` key + a deployed Cloudflare relay. A user who has
  paid nothing can run the Mac app, pair over LAN, and approve in the foreground —
  but the moment their phone is locked and off-LAN, they are unreachable.
- **Foreground-only for the free user.** Even with the relay deployed, only the
  *paid* APNs path can wake the app in the background. The realistic free UX is
  therefore "buzz the human; they unlock and open the app."

**Notify-nudge** closes the *human-reachability* gap with no Apple credentials and
no Cloudflare. When a session needs approval and the companion holds no live
connection, the Mac POSTs a **content-free nudge** to a user-configured push
service (default: [ntfy.sh](https://ntfy.sh)). The phone buzzes on the lockscreen;
the user opens Reviewer 2 and approves **in the foreground**. It wakes the
**user**, not the app.

## 2. Goals / Non-goals

### Goals
- A free, no-Apple-Developer, no-Cloudflare lockscreen buzz when a session is
  blocked and the companion is not connected.
- Zero-config default (ntfy.sh, no account) + a generic-webhook escape hatch.
- Honor all five hard invariants (README "Hard invariants"; `CLAUDE.md`):
  fail-open, Mac-is-sole-authority, one reducer, E2E (content-free), local-first.
- Coexist with — and be useful *before* — APNs is configured.

### Non-goals
- **No approval UI.** The nudge is a wake signal only; the user still approves in
  the foreground app, and the decision travels back on the E2E plane keyed by
  `call_id` (`pairing.md` §5.8). The nudge never carries or accepts a decision.
- **No prompt content** — no prompt text, model output, transcript, tool args, or
  file paths. At most one optional, user-authored alias (§5).
- **Not a replacement for the live path** — it fires only when *no* companion is
  connected.
- **No reducer / seq / outbox / seal mutation** — a read-only side effect (§4).
- **Not a background-app waker.** That is APNs-only and stays paid.

## 3. How it works

### 3.1 Trigger condition
Mirror APNs path 3 (`pairing.md` §5.5 path 3, §5.7). Fire a nudge when **all**
hold:

1. **User-wakeable event** — kind `.approvalRequested` or `.choiceRequested`
   (`ControlEvent.swift:14-15`), i.e. `event_class == 0x13`
   (`ControlEventClass.attentionRequested`, `ControlEventClass.swift:40,55-56`).
   The reducer drives both to a waiting stage (`SessionLedger.swift:92,112`).
2. **No leg can deliver it live** — `!lanConnected && !hubConnected` in the
   drain task. (Post-Hub, this is the full "no leg at all" rule §11.2 called for,
   not just "no LAN peer": a phone reachable over the relay suppresses the nudge.)
3. **Disconnected past a grace window** — ≥10 s, approximating the §5.5 ">10 s
   disconnected" rule without needing the Hub leg (§8).
4. **Enabled + configured** — off by default (§6).
5. **Rate limit permits** — ≤1 / 30 s per Pairing, with backoff (§8).

Resolutions (`.approvalResolved` / `.choiceResolved`, class `0x21`) are
Companion→Host and arrive only when a companion is live, so they fail gate 1/2 and
never nudge.

### 3.2 The `NudgeNotifier` seam
A fire-and-forget, never-throwing protocol (`NudgeNotifier.swift`):

```swift
func nudge(_ signal: NudgeSignal) async -> Bool   // true ≈ 2xx; drives backoff only
```

`NudgeSignal` carries **only** `pairingID`, `eventClass`, and an optional
user-authored `label` — never a `SessionIdentity`, hostname, or path. The
`NudgeCoordinator` actor (one per Pairing) owns the config, the rate-limit clock,
and the connectivity debounce, and fires the notifier in a **detached** Task so
the bridge's serial drain never blocks.

### 3.3 Providers (default = ntfy.sh)
ntfy.sh is the only option that is simultaneously **$0**, **no-account**,
**open-source / self-hostable**, and **APNs-backed** on iOS (official app). The
topic name *is* the credential, so we treat it as a bearer secret: a long random
topic (§6) + a content-free payload. `WebhookNudgeNotifier` is the escape hatch
for any sink that accepts a neutral JSON `{title, body, event_class}` (ntfy on a
custom host, Gotify, Apprise, Pushcut, self-hosted). Telegram/Discord need
per-provider body templating — a **phase-2 TODO** (§9, §11), so the §9 "covers
Telegram/Discord" reach is *not* claimed for phase 2.

### 3.4 Data flow
```
approval_requested (no companion)              E2E plane, separate channel
        │                                      (unchanged — by call_id)
        ▼                                                 ▲
HostLANBridge.drain (.event arm) ──(read-only)──▶ NudgeCoordinator ─▶ ntfy.sh / webhook
        │  seq/seal/outbox untouched                      │
        ▼                                                 ▼  buzz (content-free)
   (live send only if companionConnected)           user unlocks, opens app,
                                                     approves in foreground
```

## 4. Wire-in point (implemented)

**Hooked in the `.event` arm of `HostLANBridge.drain()`**, gated on
`!lanConnected && !hubConnected` and placed **after** the existing `sealAndRecord`
+ `sendToPeer`. This is deliberately **not** `sealAndRecord`/`sendToPeer`
themselves: those are reused for the RESUME snapshot-replay burst (via
`replayForResume` → `sendVia`), so hooking there would make "no nudge during
replay" depend on the *incidental* fact that a RESUME implies a live leg. The
`.event` arm carries only genuinely-live events and is structurally never entered
during replay — so no-spurious-nudge-on-replay is an invariant, not a coincidence.
(`NudgeBridgeTests.noNudgeWhenALegIsConnectedIncludingReplay` pins this: a
snapshot burst containing a pending approval produces zero nudges.)

```swift
// drain(), .event arm — after the existing seal + fan-out:
case let .event(event, timestamp):
    if let frame = sealAndRecord(event, at: timestamp) {
        await sendToPeer(frame)                    // unchanged: seq/seal/outbox
    }
    if !lanConnected, !hubConnected, let nudgeCoordinator {
        // Read-only side effect. Unstructured Task so the serial drain never
        // suspends on the actor hop or the network POST (invariant #1).
        Task { await nudgeCoordinator.consider(event) }
    }
```

`nudgeCoordinator` is an optional, off-by-default property built from
`NudgeConfig` by `AppController` at host start (`nudgeCoordinator(for:pairing:)`);
nil ⇒ the whole feature is a no-op. It is **hot-swappable** via
`setNudgeCoordinator(_:)` so a Settings toggle re-applies without restarting the
legs. The coordinator also receives connectivity transitions
(`noteNudgeConnectivity` → `noteCompanion(connected:)`) from **all four** leg
signals (`.lanConnected` / `.lanGone` / `.hubConnected` / `.hubGone`), so "any leg
up = connected" drives its >10 s debounce.

## 5. Privacy (invariant #4 — content-free)

`K_pair` lives only in the Host + Companion Keychains; the relay/LAN see
ciphertext only (README "Hard invariants"; `CLAUDE.md` #4). A third-party push
sink is *outside* even the relay's privilege, so the nudge stays at or **below**
the relay's information ceiling — the 1-byte `event_class` + a routing tag
(`pairing.md` §5.4–§5.5). The nudge carries **only**:

- A generic, hardcoded body: `"Reviewer 2 needs your input"` — deliberately
  generic and plaintext-free, like the APNs path's own `"control-tower needs your
  input"` (`pairing.md` §5.5 path 3 "no payload secrets"); the two intentionally
  use distinct app-vs-system wording.
- The `event_class` tag (`0x13`).
- **Optionally** one user-authored `sessionAlias` (default *off*). It is **never**
  derived from `SessionIdentity.host` (a real hostname like `Janes-MacBook.local`)
  or `agentLocalID` (often a `$HOME` transcript path) — the two leak vectors the
  review flagged. `NudgeSignal` deliberately has **no** `SessionIdentity` field,
  so identity cannot reach a POST body even by a careless future edit.

The real, E2E-encrypted approval content is pulled by the companion over the
normal channel *after* the human opens the app.

**Bearer-secret handling.** The ntfy topic / webhook URL is itself a bearer secret
— stored only in the macOS Keychain (§6), generated from a CSPRNG
(`SystemRandomNumberGenerator`, 18 base62 chars ≈ 107 bits), and **never logged**
(the `-> Bool` delivery hint carries no URL).

## 6. Config (off by default)

Persisted as JSON in `MacKeychainStore` (account `nudge.config`) — the store the
repo already uses for Mac secrets — because the topic/URL is a bearer secret.

```
{ enabled, provider(ntfy|webhook), ntfyBaseURL, ntfyTopic?, webhookURL?,
  webhookHeaders, sessionAlias? }
```

- **`enabled` defaults to `false`.** Absent/corrupt blob ⇒ `.disabled` ⇒ the hook
  is a no-op (honors fail-open / "monitor, never gate").
- `ntfyTopic`: proposed as a long random `ct-<base62>` on first enable; the app
  surfaces the full `https://ntfy.sh/<topic>` URL to subscribe to in the ntfy iOS app.
- `sessionAlias` defaults nil (content-free).

## 7. Fail-open & local-first (invariants #1 / #5)

- **#1 fail-open.** The nudge is off by default, fired in a **detached** Task,
  never `throws` into the drain, and never awaited on the hot path. A dead
  webhook / DNS failure / timeout / non-2xx is swallowed. The POST uses a short
  timeout (request 3 s / resource 5 s) so a hung sink cannot linger. *The 200 ms
  fail-open budget binds the hook CLI / drain, **not** this POST* — the nudge is
  fully off the agent's critical path.
- **#5 local-first.** `waitsForConnectivity = false` makes "internet down" an
  immediate no-op; LAN approve/deny stays first-class on the E2E plane keyed by
  `call_id`. The nudge is a best-effort *addition*, never a dependency.

## 8. Rate limit

Mirrors the APNs contract (`pairing.md` §5.7; `relay/src/pairRoom.ts`):

- **≤1 nudge / 30 s per Pairing**, measured from the last *attempt*.
- **Exponential backoff on consecutive failures** — window = `30 s ·
  2^consecutiveFailures`, capped at 2⁵ (≈16 min). This is **reachable**, not dead
  code: `NudgeNotifier.nudge` returns a 2xx hint that `recordResult(ok:)` feeds
  back to bump/reset the counter. (Note: the relay *specifies* backoff in §5.7 but
  only enforces the flat 30 s today — this path implements it fresh.)
- **>10 s disconnect debounce** so a transient Wi-Fi blip / brief backgrounding
  doesn't buzz (approximates §5.5 without the Hub leg).
- The clock lives in `NudgeCoordinator`, **outside** `HostLANBridge`'s seq/outbox
  state, preserving the no-touch-the-seal-path constraint.

## 9. Provider comparison

| Provider | $0 | Account | Self-host | iOS push | Phase-2 ready |
|---|---|---|---|---|---|
| **ntfy.sh** (default) | yes | none | yes (Apache/GPL) | official app, APNs-backed | ✅ |
| Generic JSON webhook | varies | depends | partial (Apprise) | depends on sink | ✅ (neutral shape) |
| Gotify (self-host) | yes | self-managed | yes (best privacy) | weak (3rd-party iGotify) | ✅ via webhook |
| Telegram bot | yes | BotFather + chat_id | partial | high | ⛔ needs `{chat_id,text}` preset |
| Discord webhook | yes | server+channel | no | medium | ⛔ needs `{content}` preset |
| Pushover | **no** (~$5) | yes | no | excellent | via webhook |

All third-party sinks see whatever we POST; because the nudge is content-free, the
residual exposure is "a session needs approval at time T" — no prompt, transcript,
or args. ntfy.sh wins on the union of $0 + no-account + self-hostable + reliable
iOS; the webhook field is the power-user escape hatch.

## 10. Relationship to APNs

- **Different jobs.** APNs path 3 wakes the **app** (paid, one-tap in place).
  Notify-nudge wakes the **user** (free, foreground approve). Not mutually
  exclusive.
- **Same trigger predicate** ("frames waiting + no live companion"). Coexistence
  policy (fire both vs. prefer APNs when the relay is up) is an open question (§11).
- **Useful before APNs exists** — the only off-LAN reach for a user who hasn't
  paid $99 / deployed the relay, and a fallback if a paid user's relay is down.

## 11. Open questions / phase-2 TODOs

1. **Coexistence policy** when both APNs and notify-nudge are configured: fire both
   (double-buzz) or prefer the richer in-app APNs wake?
2. ~~**Trigger fidelity** pre-Hub~~ — **done.** The gate is now "no leg at all"
   (`!lanConnected && !hubConnected`), so a phone reachable over the relay
   suppresses the nudge. Remaining refinement: the full §5.5 "AND undelivered"
   half (today we gate on connectivity, not a per-frame ack).
3. **Per-provider templating** for Telegram (`{chat_id,text}`) / Discord
   (`{content}`) — ship named presets, or document the neutral JSON shape and steer
   power users to Apprise.
4. **Unreachable-sink surfacing** — after N consecutive failures, show a settings /
   notch indicator (without logging the secret URL); a webhook has no APNs-style
   `needs_reregister` (`pairing.md` §5.14).
5. ~~**Wire-in**~~ — **done.** §4 is applied (the `.event`-arm hook gated on
   `!lanConnected && !hubConnected`, the `AppController` builder + Settings setter,
   and `noteCompanion` transitions from all four leg signals). `NudgeTests` covers
   the headless cases: nudge on no-leg, no nudge with a leg up, no nudge on
   resolutions, no nudge during RESUME replay, throttle, backoff, and a
   content-free signal (no `id.host` / `/Users/` substring).
6. **Normative-doc update** — the §5.5 sibling entry + §5.7 cross-reference are in
   `pairing.md` (§5.5 path 4); this memo's §4/§11.2 now read "implemented".

## 12. Implementation (this branch)

Off by default — `Sources/ControlCore/Mac/`:

- `NudgeNotifier.swift` — `NudgeSignal` (content-free) + the `NudgeNotifier`
  protocol (`-> Bool`).
- `WebhookNudgeNotifier.swift` — `NtfyNudgeNotifier` (default) + generic
  `WebhookNudgeNotifier`; short-timeout ephemeral `URLSession`, fail-open.
- `NudgeConfig.swift` — Keychain-persisted, default-off config + notifier factory
  + CSPRNG `randomTopic()`.
- `NudgeCoordinator.swift` — per-Pairing actor: user-wakeable filter, >10 s
  debounce, 30 s + exponential-backoff throttle, detached fire, `recordResult`.

Wired in:

- `HostLANBridge.swift` — the §4 `.event`-arm hook (gated on no-leg), the
  `noteNudgeConnectivity` debounce feed on all four leg signals, and
  `setNudgeCoordinator(_:)` for a hot Settings swap.
- `AppController.swift` — `nudgeCoordinator(for:pairing:)` builds it from
  `NudgeConfig` at host start; `setNudgeEnabled` / `setNudgeAlias` /
  `regenerateNudgeTopic` persist + hot-swap on the live bridge.
- `SettingsWindow.swift` — the "Off-LAN Nudge (free)" section: enable toggle,
  the `ntfy.sh/<topic>` subscribe line, topic rotation, optional alias.
- `Tests/ControlCoreTests/NudgeTests.swift` — coordinator policy + bridge wire-in
  + pure config (13 tests).
