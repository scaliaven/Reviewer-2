# CompanionApp (iOS)

Thin iOS app target for the Reviewer 2 companion.

The app shell lives here; most logic lives in the Swift package target
`ControlPhone` so it remains testable with `swift build` / `swift test` on macOS.

## Two editions (free vs paid)

Per `docs/free-vs-paid.md`, the split axis is **network reach**, and the gate is
**which app you install** — there is no in-app paywall:

| Edition | Target | Bundle id | Display name | Networking |
|---|---|---|---|---|
| Paid (full) | `CompanionApp` | `com.reviewer2.companion` | Reviewer 2 | LAN **and** off-LAN (Cloudflare relay / Hub) |
| Free (LAN-only) | `CompanionAppFree` | `com.reviewer2.companion.free` | Reviewer 2 Free | LAN / Wi-Fi only |

Both targets compile the **same** sources; the only fork is the free target's
`R2_LAN_ONLY` compile condition, which makes the app shell construct
`CompanionRootView(edition: .lanOnly)`. That `edition` value then drives every
off-LAN gate in the shared `ControlPhone` library (it cannot be a compile fork —
SwiftPM does not propagate an app target's active-compilation-conditions into the
package, so the library is **runtime**-gated by `CompanionEdition`):

1. **Build flag** — `CompanionAppFree` sets `R2_LAN_ONLY` in both Debug *and*
   Release; `CompanionApp` never defines it.
2. **Shell fork** — `CompanionApp.swift` picks `.lanOnly` under `#if R2_LAN_ONLY`.
3. **UI hidden** — the "Pair through a relay instead" affordance and its help
   text render only when `edition.offLANEnabled`.
4. **Refuses to dial** — `startHubPairing` fails closed unless
   `edition.allowsHubPairing`.
5. **Restore clamp** — `restorePersistedPairing` routes any persisted Hub URL
   through `edition.effectiveHubURL`, which returns `nil` for the free build
   (so a relay URL migrated from a paid install can never light the relay leg).
6. **Persist clamp** — `persistCompanion` writes an empty Hub URL for the free
   build, so a relay address can never linger in the Keychain.

The pure decision logic (`CompanionEdition`) is platform-agnostic so it is pinned
by `Tests/ControlPhoneTests/CompanionEditionTests.swift` — the free build must
**never** produce a Hub URL to dial.

The guarantee is **"no reachable path"**, not "no relay strings in the binary."
Because the gate is runtime (the shared library links the Hub code and is gated by
`edition`), a `strings` dump of the free `.ipa` will still surface relay/Hub
identifiers. They are dead code at runtime — every entry point checks `edition`
first — but the relay path is *present and unreachable*, not *absent*. This
trade-off is deliberate: it keeps the gate testable with `swift test` on macOS.

`verify-editions.sh` asserts the load-bearing pbxproj fact — `R2_LAN_ONLY` in both
free configs, in neither paid config — straight from the project file (no Xcode
needed), so the single-flag dependency can't silently regress. Run it from CI or
locally:

```bash
apps/CompanionApp/verify-editions.sh
```

To build the free edition: select the **CompanionAppFree** scheme (or
`-scheme CompanionAppFree` on `xcodebuild`).

## What works now

- Pairing screen, session list, approval card, and choice card UI.
- Demo mode: local loopback (`DemoPairing` + `LoopbackHost`) with real
  X25519/HKDF/AES-GCM frame crypto.
- Hub path in app code:
  - Companion-side pairing via `/pair/claim` + `/pair/confirm`.
  - WebSocket connection to `/room/:room_id/socket`.
  - Sealed decision-frame send + inbound frame ingest into the mirror ledger.

## What is still pending

- Runtime verification of the Hub path on a real simulator/device session.
- Keychain persistence + auto-reconnect after app relaunch.
- Reconnect/backoff + explicit `resume` control-frame handling.
- Widget extension for lockscreen Live Activity rendering.

## Build and run

1. Install iOS platform components in Xcode (`Settings` -> `Components` / `Platforms`).
2. Open `apps/CompanionApp/CompanionApp.xcodeproj`.
3. Select scheme `CompanionApp`.
4. Run on an iOS simulator/device.

## Demo usage

- Tap `Use Demo Mode` on the pairing screen.
- Walk the seeded sessions and resolve approvals/choices.

## Hub usage (dev)

- Start relay locally (from repo root):
  - `cd relay && npm install && npx wrangler dev`
- In the app pairing screen:
  - Enter the 6-digit pairing code from the Host flow.
  - Keep Hub URL as `http://127.0.0.1:8787` (or your relay URL).

Note: the Hub path is wired, but local end-to-end validation is still marked
in-progress until simulator/device verification is completed.
