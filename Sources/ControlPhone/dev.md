# iOS Dev Tracker

Status of the remaining iOS companion work. Updated after each checkpoint.

## Done

- [x] Keychain persistence — `KeychainStore` + `PersistedPairing` survive app kills/relaunches, restore `FrameLink` + seq counters, auto-reconnect on launch
- [x] Bonjour LAN transport — `LANSocketClient` (NWBrowser + NWConnection) discovers Mac on same Wi-Fi via `_control-tower._tcp`, connects TCP, exchanges frames via `FrameStream` length-prefix framing
- [x] Transport manager — `TransportManager` bridges `TransportSelector` state machine with real adapters: LAN preferred, Hub fallback, heartbeat timer for APNs eligibility
- [x] Reconnect / RESUME hardening — Hub reconnect with exponential backoff (1s → 30s max), `since=N` RESUME control frame on connect/reconnect, `ControlFrame` type for heartbeat/RESUME/RESET
- [x] Relay URL configurable — stored in `PersistedPairing` (V1 binary encoding with backward-compatible decode), set during pairing, restored on relaunch
- [x] Control frame infrastructure — `ControlFrame` enum (resume, resumeAck, heartbeat, reset) with encode/decode, `FrameLink.sealControl()` method, inbound control frame filtering in `TransportManager`

## Remaining

### 3. Hub path end-to-end verification
- [ ] Standalone integration test: run local `relay/` worker (`npx wrangler dev`), pair iPhone → Hub → Mac loop, send approval, verify ledger advances
- [ ] Document relay deployment steps for off-LAN testing

### 5. Widget / Live Activity extension
- [ ] Xcode ActivityKit extension target in `apps/CompanionApp`
- [ ] `ControlTowerActivityAttributes` implementation (already typed in `LiveActivity/`, needs the extension target)
- [ ] Lock-screen permission card rendering (Allow/Deny buttons)
- [ ] Update budget management — coalesce updates on phase transitions, respect ActivityKit's per-hour cap

### 6. APNs push entitlements
- [ ] Register for push on first launch, surface device token to Mac
- [ ] Mac-side token registration with relay
- [ ] APNs push payload handler on iPhone — wake Hub socket on push arrival
- [ ] Critical alert entitlement (optional, for "decision needed" pushes when phone is on DND)

### 7. App Store signing
- [ ] Apple Developer Program enrolment ($99/yr)
- [ ] Provisioning profile with Push Notifications + Live Activities entitlements
- [ ] Distribution certificate + App Store Connect app record
- [ ] Build + upload pipeline (`xcodebuild archive -exportArchive`)

## Notes

- LAN discovery matches Mac by service name = `roomID.uuidString`. Mac must advertise `_control-tower._tcp` with this name (not yet implemented on Mac side).
- RESUME control frame (`since=N`) is sent on both LAN connect and Hub reconnect. Mac-side handler not yet implemented — Mac needs to replay events from its ledger.
- Heartbeat frames sent every 3s over active transport.
- Phase ordering: Hub e2e verification (3) → Live Activity (5) → APNs (6) → App Store (7).
- Local-first first: LAN path works before relay/APNs.

## Known issues — audited 2026-06 (multi-agent verification)

Fixed this pass: heartbeat is now a `Task` loop (the `Timer` never fired on the
actor executor — no RunLoop); a nil-transport blip no longer drops the paired UI
to `.unpaired` (holds `.reconnecting` and lets the background reconnect recover);
the launch-path `URL(string:)!` is guarded; LAN send errors now `fireClose` →
fail over; `ControlFrame.decode` is `startIndex`-safe; the iOS approval card now
renders the expandable "what you're approving" body (parity with the Mac island).

Deferred (need a real Mac Host transport or a larger refactor before they bite):
- [med] `HubSocketClient.connect()` returns before the WS actually opens, so the
  selector can mark `.hub` up prematurely. Fix: URLSession delegate +
  continuation; only mark connected on `didOpenWithProtocol`.
- [med] Overlapping reconnect loops: a superseded client isn't `disconnect()`ed
  before `self.hub` is reassigned, and there's no `isReconnecting` guard; backoff
  also resets each cycle. Fix together with the open-confirmation above.
- [med] Two outbound seq writers in the companion→host direction
  (`CompanionAppModel.companion.seal` vs `TransportManager`'s control-frame seals,
  which mint a fresh `FrameLink` at seq 0). Inert today (no Mac `FrameLink`
  ingests with the replay guard), but fix before wiring the Mac Host: route ALL
  seals through one shared, persisted `FrameLink`.
- [med] Mac GUI pairing always defaults to loopback `127.0.0.1:8787` — add a Hub
  URL field so a first pairing can target a deployed relay.
