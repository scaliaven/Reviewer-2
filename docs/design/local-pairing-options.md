# Simpler Local Pairing — Investigation & Options

**Status:** Investigation / options — **non-normative** (does not supersede `pairing.md`; it feeds a future decision).
**Date:** 2026-06-09
**Trigger:** Field testing surfaced two pains — (a) pairing/operation requires both devices on the **same Wi-Fi**, and (b) when that network's mDNS is flaky the phone simply can't find the Mac, with no fallback.

> **Update (2026-06-11):** **Option C shipped (foreground).** The off-LAN Hub relay
> (Option C) is now built and deployable — see `pairing.md` §5.5 path 2 / §5.7. That removes the
> *different-networks* limitation, but **not** the same-LAN mDNS-reliability pain this
> memo was written for, so **Options A (QR pairing) and B (manual-IP fallback) remain the
> open recommendation** (§3) and are still unbuilt. APNs background wake (path 3) and the
> free notification-nudge ([`notify-nudge.md`](./notify-nudge.md)) are the other phase-6
> follow-ups. The §1 "designed but not built" text below predates this and is corrected
> inline.

---

## 1. Current state (what actually runs today)

Both the pairing handshake **and** the live session link are LAN/Bonjour-only:

| Leg | Phone side | Mac side | Bonjour service |
|---|---|---|---|
| Pairing handshake (6-digit) | `LANPairingDiscovery` (`NetServiceBrowser`) | `LANPairingServer` + `PairingRoom` | `_control-tower-pair._tcp` |
| Live session traffic | `LANSocketClient` (`NWBrowser`) | `LANSocketServer` / `HostLANBridge` | `_control-tower._tcp` |

The off-LAN paths were **designed but not built** when this memo was written; **as of 2026-06-11, Option C's Hub websocket (`pairing.md` §5.5 path 2) shipped (foreground)** — the relay deploys to Cloudflare's free tier (`new_sqlite_classes`) and the Mac drives a Hub leg (`HostHubSocketClient` / `HostLANBridge`). Path 3 (APNs wake-up) remains phase-6. The phone's Hub leg (`TransportManager` / `HubSocketClient`) activates **only** if you pair via `startHubPairing(hubURL:)`, which requires typing a relay URL by hand (`CompanionAppModel.swift:204`).

**Consequences observed in the field:**
1. **Same-network is mandatory** — for pairing *and* for staying connected. This is by design, not a bug.
2. **mDNS is the single point of failure.** Discovery is pure Bonjour; if it returns nothing in 6 s you get *"No Mac found on this Wi-Fi."* (`CompanionAppModel.swift:186`). `pairing.md` §6.1 already flags that corporate/VPN Wi-Fi commonly disables mDNS reflection — so the phone can fail to see the Mac even when both are on the same LAN.
3. **No fallback.** When Bonjour fails there is no plan B — no QR, no "type the Mac's address." Confirmed: no camera/QR on the phone; "QR" appears only in `PairingClient.swift` doc comments, never built.

**Invariant guardrails for any option below:** #4 (E2E only — every frame is sealed under `K_pair` by `FrameCodec` *before* it touches any socket; a carrier change never weakens this) and #5 (local-first — LAN pairing must keep working with the internet down).

---

## 2. Options

### Option A — QR code carrying the Mac's address (skip Bonjour for discovery)

The Mac renders a QR encoding `{ host-or-IP, port, 6-digit-code }` (it already knows its own LAN IP and the port `LANPairingServer` bound). The phone scans it and builds the `URLSessionPairingHTTP(baseURL:)` directly from the embedded `http://<ip>:<port>` — **no `NetServiceBrowser` resolve at all**. The existing six-digit handshake + fingerprint confirm run unchanged on top.

- **Removes the fragile step.** mDNS discovery is exactly the part that breaks on enterprise/VPN Wi-Fi; this routes around it while staying same-LAN and relay-free (honours #5).
- **Fewer user steps.** Scan replaces "read 6 digits → phone browses → hope it resolves." (The 6-digit code can stay inside the QR as the handshake secret, so the fingerprint-confirm safety step is unchanged.)
- **Cost:** a QR-render view on the Mac (encode IP+port+code) and a camera/QR-scan view on the phone (`AVFoundation` / `VisionKit` `DataScannerViewController`) — plus reusing the same path for the **session** leg so post-pairing reconnect can also dial the IP directly instead of re-browsing Bonjour. Camera permission string required.
- **Caveat:** the embedded IP is a DHCP lease — if the Mac's LAN IP changes later, a *reconnect* that hard-codes it breaks. Mitigation: persist `host.local` (mDNS name) **and** last-known IP, try IP first then fall back to Bonjour/name. So QR replaces discovery for *bootstrap*, while Bonjour stays as one of several reconnect strategies rather than the only one.

### Option B — Manual "connect by address" fallback (smallest)

Add a text field on the phone's pairing screen: *Connect by address* → `192.168.x.x:port`. Used when Bonjour finds nothing. The Mac already shows the port (it's in the stderr banner / could be shown under the notch). Everything downstream is unchanged — it's just a non-mDNS way to obtain the same base URL.

- **Tiny.** No camera, no new framework — one field + validation, reusing `URLSessionPairingHTTP`.
- **Unblocks the mDNS-dead case** immediately.
- **Cost to the user:** typing an IP and a port is clumsy; easy to mistype. Best shipped *with* A (QR is the happy path, manual is the escape hatch) rather than alone.

### Option C — Off-network via the Hub relay (the real "any network" answer; big)

Implement `pairing.md` §5.5 paths 2–3: deploy the Cloudflare Worker + Durable Object, stand up the Host/Companion Hub websockets, and add APNs wake-up. Then the two devices need not share a network at all; the relay sees ciphertext only (#4).

- **The only option that removes the same-network requirement.** A/B make local pairing *robust*; only C makes it *work apart*.
- **Cost is large and partly external:** a deployed relay (DNS, secrets, ops), an Apple Developer account + APNs `.p8` for silent pushes, the iOS background-socket lifecycle (`pairing.md` §6.2), token rotation/revocation, and the resume/outbox over the Hub leg. This is the phase-6 body of work, not an afternoon.

---

## 3. Recommendation

Ship **A + B together** as the next local-pairing iteration: QR is the happy path (kills the mDNS dependency that's actually biting), manual-IP is the typed escape hatch, and Bonjour stays as a best-effort *reconnect* strategy rather than the sole bootstrap. Both keep the relay-free, internet-down property (#5) and the byte-for-byte handshake/crypto unchanged. Defer **C** to its own phase-6 track — it's the correct answer to "different networks," but it carries deployment + Apple-credential weight that A/B don't, and it shouldn't gate fixing the same-LAN reliability problem the field test hit first.

Open sub-questions if we proceed with A: QR payload format (raw `{ip,port,code}` JSON vs a `control-tower://pair?...` URL scheme), and whether the session-leg reconnect should prefer last-known-IP or mDNS name first (§2A caveat).
