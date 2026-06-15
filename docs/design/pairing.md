# Pairing Handshake and Transport Routing — Design Memo

**Status:** Draft for review
**Author:** control-tower core
**Date:** 2026-05-31
**Sources cited:** `MioIsland/ClaudeIsland/Services/Sync/*.swift`, `MioIsland/ClaudeIsland/UI/Views/PairPhoneView.swift`, `MioIsland/ClaudeIsland/Models/{Redemption,SubscriptionState}.swift`, `MioIsland/README.zh-CN.md`

---

## 1. Scope

This memo specifies how a control-tower Mac client pairs with one or more iOS companion devices, how data flows between them after pairing, and the trust model that protects that channel. It draws architectural inspiration from MioIsland (a prior-art Mac↔iPhone pairing system released under CC BY-NC 4.0) but reuses no code, type names, or distinctive identifiers from that codebase.

## 2. What MioIsland does (factual summary)

### 2.1 Pairing handshake

MioIsland's user-visible pairing artefact is a **QR code shown on the Mac plus a short alphanumeric "shortCode" displayed underneath it**. The phone scans the QR. The Mac's "Pair iPhone" surface generates the QR payload (`PairPhoneView.swift:496-526` and `:979-998`) as a small JSON object containing two fields: the configured server URL and the Mac's permanent short code. The short code is *not* a one-time-use 6-digit number — it is allocated lazily by the relay server on first device registration (`ServerConnection.swift:434-446`) and persists for the lifetime of the Mac install. The phone reads the QR, hits a `POST /v1/pairing/code/redeem` endpoint on the named server, and a server-side row called a "DeviceLink" gets written between the two device identities.

There is **no Apple-ID sign-in, no Bluetooth handshake, no Bonjour scan**. The handshake is entirely mediated by an HTTP relay; the QR code is essentially a serialised "server address + lookup key" tuple.

Notice an asymmetry: the short code is *the Mac's* identity, not a per-pairing nonce. Re-showing the QR after the first pairing offers the *same* code; additional iPhones can scan and link without invalidating the previous link. There is no rotation, no expiry, no confirmation step that surfaces a fingerprint on both screens.

### 2.2 Underlying device identity

When a Mac first contacts the configured server it runs an authentication exchange (`ServerConnection.swift:111-152`). The Mac generates (or loads from Keychain) an asymmetric identity key via a `KeyManager` helper sourced from a separate `CodeLightCrypto` module. It then signs a random challenge with that private key, sends `{publicKey, challenge, signature}` to `POST /v1/auth`, and receives back a bearer token plus an assigned `deviceId`. The bearer token persists in Keychain keyed by server URL.

So the trust pattern is: long-lived per-device keypair → server-issued JWT-shaped bearer token → all subsequent calls (HTTP and the Socket.IO connection) carry that token in the `Authorization` header. The QR/shortCode flow is layered *on top of* this already-authenticated channel; it never carries key material itself.

### 2.3 Transport between Mac and iPhone

There is exactly one path: **a Socket.IO long-lived websocket from each device to a shared relay server** (`ServerConnection.swift:156-287`). The Mac opens `socket.io` on `/v1/updates` with the bearer token. The iPhone (judging from the server-side endpoints the Mac talks to) does the same. The relay fans messages out by deviceId; every event between Mac and iPhone — phone-to-Mac text, "type a control key", "read the screen", new session creation, phase changes, tool-call status — is a Socket.IO event named `message`, `update`, or `rpc-call` (see `MessageRelay.swift:210-228` for outbound phase events and `ServerConnection.swift:208-285` for the inbound handlers).

Large image payloads use a sidecar HTTP blob store: the sender uploads a binary blob, gets a `blobId`, and ships only the ID through the socket; the receiver downloads via `GET /v1/blobs/<id>` and acks with a `blob-consumed` event so the server can delete (`ServerConnection.swift:321-354`, `SyncManager.swift:298-322`).

There is **no Bonjour fallback** for LAN-direct connectivity. There is no APNs path inside the Mac sources at all — no `pushToken`, no `UNNotificationRequest` for the phone, no Apple Push device-token registration. The Mac-side `PermissionAlertNotifier` does use `UNUserNotification`, but only for *local Mac notifications* nudging the user to re-grant Accessibility TCC permission to MioIsland itself (`PermissionAlertNotifier.swift:141-163`). It is unrelated to the phone delivery path.

The README confirms this directly: MioIsland's documented Chinese proxy exclusion list explicitly lists `island.wdao.chat` as their own relay server and notes that traffic should go to it directly because routing through an external proxy "adds latency and a failure point" (`README.zh-CN.md:160`).

### 2.4 Role of `island.wdao.chat`

`island.wdao.chat` is **the centralised relay server the public MioIsland binary connects to by default**. It hosts the HTTP endpoints (`/v1/auth`, `/v1/pairing/redeem-code`, `/v1/pairing/links`, `/v1/devices/me`, `/v1/blobs/*`, `/v1/subscription/status`) and the Socket.IO `/v1/updates` namespace. Although the Mac UI permits self-hosting — the user must paste their own server URL into the pair-phone panel before a QR will generate (`PairPhoneView.swift:341-433` and `:650-747`) — the documented and presumably common deployment path is the author-operated single tenant `island.wdao.chat`.

The relay is the choke point for *everything*: terminal state, message text, image blobs, trial/subscription status, RPC calls back to the Mac shell. It is therefore both a single point of failure and a position of total trust. (See §4.)

### 2.5 Auth and encryption posture

- **Wire encryption:** TLS to the relay (the server URL is required to be `http(s)://`, and the QR-payload code path validates this). Force-websockets is enabled on the Socket.IO config (`ServerConnection.swift:177`). So the Mac↔server and presumably iPhone↔server hops are protected against passive network eavesdroppers.
- **End-to-end encryption between Mac and iPhone:** The codebase imports a module called `CodeLightCrypto` and instantiates a `MessageCrypto` field on `ServerConnection`, but that field is declared and **never actually invoked** in the Sync layer files I read. All message bodies sent through `connection.sendMessage(...)` are plaintext JSON (`MessageRelay.swift:223-227` and `SyncManager.swift:432-443`). The Mac's localised pair-panel body string claims "your messages sync through it end-to-end encrypted — the server never sees plaintext" (`Localization.swift:286`), but the code itself does not realise that claim in the paths I traced. Either (a) the server proxies opaque bytes that the iPhone alone decrypts (no evidence in the Mac code), (b) E2E was scaffolded and stubbed out, or (c) the UI copy is aspirational. For the purposes of our clean-room implementation we should treat the MioIsland posture as "TLS-only to a fully-trusted relay" and design for the stricter property ourselves.
- **Per-message auth:** The bearer token plus a `deviceId`. The relay decides who sees what.

### 2.6 Permission alerts to the phone (tool approvals)

There is no dedicated push channel. When a Claude tool call enters the "needs human approval" state on the Mac, the Mac's session-tracking layer emits a session-state change. The relay flattens that into a `phase` event of shape `{type:"phase", phase:"waiting_approval", toolName:"Bash", lastUserMessage:"...", lastAssistantSummary:"...", timestamp:...}` and sends it over the same socket as everything else (`MessageRelay.swift:141-228`). The iPhone receives it as another `update` event. The user-visible "approve / deny" alert is rendered by the iPhone app from that phase event. If the iPhone app is *not running* and not holding a socket connection, the alert is **not delivered** until the iPhone reconnects — no APNs wake-up path exists in the Mac sources.

### 2.7 Reply path (approve / deny / message)

Same socket, opposite direction. The phone sends `{type:"user", text:"..."}` (or `{type:"key", key:"escape"}`, or `{type:"read-screen"}`) inside a server `new-message` event. The Mac receives it via the `socket?.on("update")` handler (`ServerConnection.swift:220-246`) and dispatches into `TerminalWriter.swift` to type the bytes, fire the key, or capture the screen. Approval of a tool call is implemented by sending the literal keystroke ("enter" or "1" or whatever) the Claude TUI is currently waiting on — there is no first-class "approve this tool ID" RPC. The iPhone effectively drives the Mac terminal as a remote keyboard.

### 2.8 Offline behaviour

Limited. The Mac re-pushes the entire chat history (count-based diff) every time the socket reconnects, so an iPhone that drops off and rejoins will eventually catch up via the per-session `syncedItemCounts` bookkeeping (`MessageRelay.swift:253-358`). But there is no explicit "deliver-when-online" outbox, no sequence-number gap-detection protocol on the phone side, and no push-notification waker. If the *Mac* is offline, the phone simply cannot reach the relay-mediated path either, because the relay is in the middle of every hop.

### 2.9 Multi-device cardinality

One Mac can be linked to **many iPhones**. The Mac's pairing panel renders a "Linked Devices" list returned by `GET /v1/pairing/links`, with per-device delete buttons (`ServerConnection.swift:467-503`, `PairPhoneView.swift:277-323`). Each linked iPhone is its own row keyed by `deviceId`. No per-link cryptographic state is visible: all linked iPhones share the same Mac-side bearer token, the same Mac-side identity key, and the same QR-derived short code. Unlinking is a single server DELETE; the server is described as "cascade-deletes push tokens if no links remain" but no push-token registration code path exists in the Mac sources. This implies push token storage is exclusively an iPhone-side concern and the Mac is unaware of it.

The reverse direction — one iPhone to many Macs — also appears supported (the same Pair-iPhone UI is used by any Mac the user runs MioIsland on, and each Mac gets its own deviceId).

### 2.10 RPC surface from phone to Mac

A second event class travels alongside `update`/`new-message`: the Mac registers itself as the executor of an RPC method named for the session ID (`RPCExecutor.swift:19-30`) and the relay routes incoming `rpc-call` events to the registered handler (`ServerConnection.swift:209-217`). The supported RPC verbs are `bash`, `readFile`, `writeFile`, and `listDirectory` (`RPCExecutor.swift:52-64`). This effectively gives the iPhone an arbitrary-code-execution channel on the Mac, subject only to bearer-token possession and relay trust. There is no per-call confirmation surface and no allow-list of which paths or commands are reachable.

We will *not* replicate this surface in control-tower. Any host-side actions the Companion can request will be enumerated, allow-listed, and individually labelled in the protocol; bash-arbitrary is out.

---

## 3. Strengths worth borrowing

### 3.1 Server-issued opaque "device handle" decoupled from the user-visible code

The architecture cleanly separates *the cryptographic identity of a device* (long-lived keypair, server-issued bearer token, server-issued deviceId UUID) from *the user-visible "find me" identifier* (short code shown on screen, embedded in the QR). This means we can rotate, expire, or revoke the user-visible identifier without touching the trust root.

We should keep this separation: the on-screen six-digit pairing code in our design exists only to bootstrap the secure channel, then is discarded. Long-term identity is a server-stored handle plus a per-device keypair.

### 3.2 Lazy server-side allocation of the public identifier

MioIsland's shortCode is allocated by the server on first contact, not embedded in the binary or generated client-side. This keeps the design self-hostable: any compliant relay can mint its own identifier space without coordinating with the client. We will follow the same pattern: pairing codes are *minted by whichever relay (or Worker) the Mac is talking to*, never by the client offline.

### 3.3 QR-as-bootstrap, short-code-as-fallback

Shipping both a QR and a typed short code is good UX. Camera permission failures, screen reflection, lockscreen widgets — there are many real cases where typing six digits is the only path. We will keep both surfaces.

### 3.4 One transport for everything; multiplex by event type

MioIsland makes a deliberate decision to use one Socket.IO channel for messages, phase updates, RPC calls, blob-consumption acks, and subscription-state pushes. The architectural payoff is that *liveness, ordering, and reconnect handling are solved exactly once*. We should keep this property in our control-tower transport: one logical channel per pairing, all event types share the same reconnect/sequencing machinery.

### 3.5 Sidecar blob store for large payloads

Sending images as binary through a JSON message channel is painful (base64 overhead, head-of-line blocking). MioIsland's `blobId`-with-HTTP-fetch pattern (and the explicit `blob-consumed` ack so the server can free storage) is clean. We will do the same: anything over, say, 16 KB gets posted to a blob endpoint and only the handle traverses the message channel.

### 3.6 Host-scoped persistence

`SyncManager.swift:55-67` re-keys all persisted state (trial record, subscription state) by the host of the currently configured server URL. Switching servers cleanly discards stale UI state. We should do the same in our keychain layout — never share derived-key entries across relays.

### 3.7 Heartbeat with jittered reconnect

The Socket.IO config sets `reconnectWaitMax(30)` and `randomizationFactor(0.5)` (`ServerConnection.swift:165-182`), with an explicit comment noting that a 5-second cap without jitter created a thundering herd against the server during network blips. We should write our reconnect logic with this property baked in from day one.

### 3.8 Hard timeouts on every shell/AppleScript dispatch

The `runShellWithTimeout` helper in `TerminalWriter.swift:26-73` exists because raw `Process.waitUntilExit()` on the main thread caused production hangs. SIGTERM at `timeout`, SIGKILL at `timeout+grace`. We should follow the same shape in any host-side subprocess invocation our agent makes.

### 3.9 Echo-loop suppression on phone-injected messages

`SyncManager` keeps a small per-session ring of "what did the phone just type into the terminal" entries and consumes them when the corresponding chat item appears in the local JSONL (`SyncManager.swift:73-98`, `MessageRelay.swift:282-288`). Without this dedup the Mac would round-trip the phone's own message back to the phone as if the user had typed it locally. We will have an analogous problem (host-side echo of Companion-originated events) and should design the message flow with explicit "origin device" tags so dedup is straightforward and does not depend on time-window heuristics.

### 3.10 Client-version gate at the transport edge

The Mac stamps an `X-Client-Version` header on every HTTP request (`ServerConnection.swift:73-91`) and gates on HTTP 426 from the server (`ServerConnection.swift:97-107`) so an outdated client gets a clean "upgrade required" surface instead of silent protocol drift. We should adopt the same pattern at the Hub boundary from day one — version-gating is far cheaper to add up front than to retrofit during a breaking protocol change.

---

## 4. Weaknesses or things to do differently

### 4.1 The relay sees plaintext

MioIsland's pair-phone UI advertises end-to-end encryption, but the message bodies sent over the socket are unencrypted JSON. The relay (and anyone who compromises it, or compels its operator) can read every prompt, every model response, every screen capture, and every approval keystroke. For a tool whose entire value proposition is forwarding the contents of developer terminals, this is an unacceptable property at scale. We will use real authenticated encryption end-to-end and reduce the relay to ciphertext routing.

### 4.2 The relay is a hard centralisation point

The single SaaS relay (`island.wdao.chat`) is the only way for the public binary to function out of the box. Even self-hosters lose direct connectivity if their server goes down. There is no LAN-direct fast path, so two devices sharing a Wi-Fi network must still round-trip through the cloud. We will add Bonjour/LAN as a higher-priority transport.

### 4.3 No APNs wake-up

Without push notifications, a backgrounded iPhone with no live socket misses every alert until the app is reopened. For an "approve this dangerous tool call" surface, this defeats the purpose. We will add an APNs path of last resort.

### 4.4 The pairing identifier never rotates and is not bound to a fresh secret

The MioIsland shortCode is permanent and shared across every pairing event the Mac will ever do. If a screenshot leaks, anyone who knows the server URL can link a rogue iPhone. There is no out-of-band confirmation step (e.g., "compare these four words on both screens"). We will use a short-lived (≤ 5 minute) pairing code that is single-use, bound to a fresh ephemeral keypair, and confirmed by a derived-key fingerprint on both screens.

### 4.5 All linked iPhones share the Mac's identity key

There is no per-link key derivation. A compromise of one iPhone's bearer token equals a compromise of the Mac's session state for every linked phone. We will derive a separate symmetric key per pairing so revoking one device cannot decrypt traffic to another.

### 4.6 Approval semantics ride on terminal keystrokes

Tool-approval responses are sent as raw "type the digit 1 into the cmux pane" — they are not first-class events. This is brittle (any change to the Claude TUI's prompt layout silently breaks it) and racy (a delayed keystroke can land in the wrong context). We will model approvals as typed RPCs with an explicit tool-call identifier the Mac binds to its agent state machine.

### 4.7 No replay-on-reconnect protocol

When the socket drops, the Mac happens to recover by re-syncing chat items from a per-session counter. There is no general sequence-number-based replay request, no acknowledgement protocol, and no guarantee against double-delivery beyond per-message localIds. We will use explicit per-pairing sequence numbers and a `since=<seq>` resume request.

### 4.8 The RPC surface is too wide

As noted in §2.10, the iPhone can ask the Mac to run arbitrary `bash` strings. We reject this as a design point. Any host action requested by the Companion in control-tower must (a) be a named verb from a closed set, (b) have human-readable args, (c) be auditable by `pairing_id`. If the user wants raw shell, that is a Mac-local terminal feature, not a remote API.

### 4.9 Capability scanning runs unconditionally

`CapabilityScanner.swift` walks `~/.claude/commands`, `~/.claude/skills`, plugin caches, project-local `.claude` directories, and the global `~/.claude.json` file every 10 minutes and uploads the result to the relay (`SyncManager.swift:369-386`). The data is mostly innocuous, but the project-path field reveals filesystem layout, and the upload happens whether or not any Companion is actively listening. We will gate equivalent uploads on (a) an active Pairing in the foreground, (b) an explicit user opt-in for off-foreground sync, and (c) a path-redaction step that strips `$HOME` prefixes before they ever leave the device.

### 4.10 No fingerprint surface for the user

There is no point in the MioIsland pairing flow where the user is asked to compare a value on both screens. Anyone who can intercept the QR scan and substitute their own pubkey could potentially MITM the link (though TLS makes this hard in practice, the protocol does not depend on TLS for integrity). We will surface a short fingerprint on both screens and require an explicit "Match" tap on the Companion as part of confirmation.

---

## 5. Our design for control-tower's pairing and transport

We name our transport-and-pairing subsystem **the Bridge**. The Mac side is the **Bridge Host**; the iOS side is the **Bridge Companion**. The cloud component is the **Bridge Hub** (a Cloudflare Worker fronting a Durable Object). Everything below uses these names and avoids MioIsland's vocabulary.

### 5.1 Trust and naming model

- A **Pairing** is a long-lived 1:1 relationship between one Bridge Host and one Bridge Companion, identified by a server-issued `pairing_id` (UUIDv4). One Host may participate in N Pairings concurrently (one per Companion device).
- Each Pairing has its own **room** inside the Bridge Hub — a single Cloudflare Durable Object instance.
- Each Pairing owns a **derived symmetric key** held in the Host Keychain and the Companion Keychain. The Hub never sees it.

### 5.2 Pairing handshake — six-digit code + X25519 ECDH

The handshake is bootstrapped by a six-decimal-digit numeric code (displayed on the Host) plus an X25519 ephemeral key exchange. The Hub mediates message-passing but never sees either party's private key.

```
                       Host                    Hub                    Companion
                        |                       |                          |
1. Open pair view       |---POST /pair/open --->|                          |
   (generates EK_h)     |   {host_pubkey_h}     |                          |
                        |<--{pairing_code,      |                          |
                        |    room_id,           |                          |
                        |    host_poll_token}---|                          |
2. Show 6 digits        |                       |                          |
   + QR(room_id,code)   |                       |                          |
                        |                       |                          |
3. Companion scans      |                       |<--POST /pair/claim-------|
   QR (or types code).  |                       |   {pairing_code,         |
   Hub validates code   |                       |    companion_pubkey_c}   |
   one-shot, 5-min TTL  |                       |                          |
                        |                       |---{host_pubkey_h}------->|
4a.Host POLLS for the   |--GET /pair/poll------>|  (the Host has no inbound |
   companion key (it    |   Bearer              |   push channel before     |
   has no inbound push  |   host_poll_token     |   K_pair; see Step 4a     |
   channel): 202 until  |                       |   prose below)            |
   claimed, then 200.   |<--{companion_pubkey_c}|                          |
4. Both sides compute   |                       |                          |
   shared = X25519(     |                       |                          |
     own_priv,          |                       |                          |
     peer_pub)          |                       |                          |
5. Both derive K_pair   |                       |                          |
   via HKDF-SHA256:     |                       |                          |
     salt = room_id     |                       |                          |
     info = "control-   |                       |                          |
       tower v1 pair"   |                       |                          |
     length = 32 bytes  |                       |                          |
6. Compute fingerprint  |                       |                          |
   fp = SHA256(K_pair   |                       |                          |
        ‖ room_id)[0:6] |                       |                          |
   render as 6 emoji or |                       |                          |
   3 words.             |                       |                          |
7. Both screens show    |                       |                          |
   the same fp. User    |                       |                          |
   taps "Match" on the  |                       |                          |
   Companion.           |                       |                          |
                        |                       |<--POST /pair/confirm-----|
                        |                       |   {fp_hash}              |
                        |---POST /pair/confirm->|                          |
                        |   {fp_hash}           |                          |
                        |                       |                          |
8. Hub verifies both    |                       |                          |
   fp_hash values are   |                       |                          |
   identical, then      |                       |                          |
   issues pairing_id +  |                       |                          |
   two scoped bearer    |                       |                          |
   tokens.              |                       |                          |
                        |<--{pairing_id,        |                          |
                        |    host_token}--------|                          |
                        |                       |---{pairing_id,---------->|
                        |                       |    companion_token}      |
9. Both sides write     |                       |                          |
   {pairing_id, K_pair, |                       |                          |
    token} to Keychain. |                       |                          |
   EK_h and EK_c are    |                       |                          |
   zeroised.            |                       |                          |
```

**Step 4a — Host learns `companion_pubkey` (poll).** Step 4 needs each side to hold the *peer's* public key. `/pair/claim` (step 3) returns `host_pubkey` to the Companion, but the Host has no symmetric route to learn `companion_pubkey` — the Companion never calls back to it. So at `/pair/open` the Hub also mints a single-purpose **`host_poll_token`** (distinct from the post-confirm bearer, which does not exist yet) and returns it to the Host. The Host then polls `GET /pair/poll?room_id=<id>` with `Authorization: Bearer <host_poll_token>`:

- before the Companion has claimed → HTTP `202 {status:"awaiting_claim"}` (the Host re-polls);
- once claimed → HTTP `200 {companion_pubkey}`, and the Host derives `K_pair` (step 5).

The poll token is constant-time-compared and is **cleared at `/pair/confirm` success** (step 8), so it cannot read room state once the handshake completes. It carries no decryption privilege; `companion_pubkey` is public material, and a relay-position swap is still caught by the step-6 fingerprint comparison.

Notes:

- The pairing code is a one-shot, single-use credential with a five-minute TTL enforced by the Hub. After five minutes or one claim attempt (success or fail), it is invalidated and the Host UI re-mints.
- Step 6's fingerprint is the verification users see. Six emoji from a 256-emoji palette = ~48 bits of entropy, more than enough to defeat a relay-position MITM that injects swapped pubkeys.
- The bearer tokens issued in step 8 are *not* key material. They authenticate the device to the Hub for routing only. All payload secrecy comes from `K_pair`.

**Relay-free LAN variant (implemented).** The handshake above is transport-agnostic — four request/response round-trips (`/pair/open`, `/pair/claim`, `/pair/poll`, `/pair/confirm`) behind the `PairingHTTP` seam (`Sources/ControlCore/Pairing/PairingClient.swift`). To honour the local-first invariant (#5 — LAN pairing works with the internet down), the Mac **serves those four routes itself** over the LAN instead of requiring the Hub:

- `Sources/ControlCore/Pairing/PairingRoom.swift` is an on-Mac actor mirroring the relay's `PairRoom` reducer (`relay/src/pairRoom.ts`) for exactly these four operations — same guard order, same single-use-on-lockout code, same TTL, same fingerprint-mismatch wipe, same mint-tokens-once rule. One instance models one pairing attempt.
- `Sources/ControlCore/Mac/LANPairingServer.swift` exposes that room as a minimal HTTP/1.1 listener advertised via Bonjour as **`_control-tower-pair._tcp`** — deliberately distinct from the post-pairing session service `_control-tower._tcp` (§5.5 path 1): the Companion has no `room_id` yet, so it browses the Mac by host name. The server's status codes + JSON keys round-trip byte-for-byte through the Companion's existing `URLSessionPairingHTTP` parser.
- The Mac Host drives its OWN side of the handshake against the same room in-process via `LocalPairingHTTP` (no socket loopback); the iPhone reaches it over real HTTP after Bonjour discovery (`Sources/ControlPhone/Networking/LANPairingDiscovery.swift`, classic `NetService` resolution → `http://<mac>.local:<port>`). On iOS this requires the app to declare `_control-tower-pair._tcp` in `NSBonjourServices` and to allow cleartext on the local link via `NSAppTransportSecurity → NSAllowsLocalNetworking` (the handshake is plaintext-free at the payload layer — every value is still X25519/HKDF/AES-GCM material — but the HTTP envelope itself is cleartext, exactly as the relay path's TLS terminates at Cloudflare).
- After both sides confirm, the Host keeps the pairing listener up for a short grace window so the Companion's final `/pair/confirm` poll can collect its token, then retires it; the post-pairing session transport (§5.5 path 1) takes over. A LAN-only pairing persists an empty Hub URL and the Companion keeps its Hub leg dark (it never dials the relay — the relay never minted that token).

Because `PairingClient` runs identically against either `PairingHTTP` adapter, the LAN and Hub paths share one tested state machine — only the carrier differs (covered end-to-end in `Tests/ControlCoreTests/LANPairingServerTests.swift`). The off-LAN case (Host and Companion on different networks) still uses the Hub-mediated flow diagrammed above.

### 5.3 Key derivation and storage

- KDF: **HKDF-SHA256**.
- Inputs: IKM = X25519 shared secret (32 B). Salt = `room_id` raw bytes (16 B from the Hub-issued UUID). Info = the ASCII literal `control-tower v1 pair`. L = 32 B.
- Output: a 256-bit symmetric key `K_pair` used as the AES-256-GCM key for all subsequent ciphertext frames between this Pairing's Host and Companion.
- Versioning the `info` string lets us rotate to `control-tower v2 pair` later without ambiguity.
- Storage: macOS Keychain with attribute `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. On iOS, the same attribute. Item account is `pairing_id`; service identifier is reverse-DNS scoped to control-tower's bundle.
- We never write `K_pair` to disk outside Keychain. Reading happens on each session bootstrap; the in-memory copy is held by an actor that zeroises on logout.

### 5.4 Per-frame encryption

Each application-level message becomes a frame. The first wire byte is the `event_class` (§5.11) so the Hub can route by intent reading exactly one byte; everything from the ciphertext onward is opaque to it. This is the canonical layout implemented identically by the Mac/iOS `FrameCodec` (Swift) and the remote edge `controlbridge.crypto` (Python):

```
frame := event_class (1 B) || seq (8 B, big-endian) || nonce (12 B)
         || ciphertext || tag (16 B)
ad    := pairing_id (UTF-8) || seq (8 B, big-endian)
         || direction_byte (1 B) || event_class (1 B)
```

- AEAD: AES-256-GCM with the derived `K_pair`, unified across every leg — Mac↔iPhone and the remote edge daemon (`ssh-bridge.md` §5.4). One byte-compatible codec serves all three runtimes.
- Event class: 1 byte from the §5.11 taxonomy, placed **first** so the Hub reads a single byte for routing/telemetry and no more. It is bound into the AD, so a relay cannot relabel a frame's class without breaking the tag.
- Nonce: 12 random bytes per frame from the system CSPRNG. A 96-bit random nonce is safe for the message volumes we expect (well below the AES-GCM safety bound).
- Sequence number: 64-bit monotonic counter per (Pairing, direction). It is carried in the clear as bytes 1..8 (big-endian) **and** bound into the AD: the header copy lets the Hub honour RESUME/RESET replay (§5.7) and lets the opener rebuild the AD without state; the AD copy makes a replay under a different seq fail the tag check. Persisted on both ends.
- Direction byte: `0x01` for Host→Companion, `0x02` for Companion→Host. Mixed into the AD so a swapped-direction relay cannot pass forgery. It is *not* a wire field — each side knows the direction it expects to receive and supplies it when opening.
- The Hub sees only the `event_class` byte (byte 0) plus the routing envelope (`pairing_id`, direction). It cannot decrypt. On any tag mismatch the receiver drops the frame and yields no plaintext (§5.14).

### 5.5 Transport multiplexer

The Bridge Host attempts transports in priority order and uses whichever is available:

1. **LAN direct via Bonjour.** Host advertises a `_control-tower._tcp` service on the local link. Companion, while in foreground and on the same Wi-Fi, browses for it. If found, a TCP socket is opened and the relay is bypassed entirely — the fastest path. (This is the *post*-pairing session transport; the *pre*-pairing six-digit handshake can also run relay-free over the LAN, on a separate `_control-tower-pair._tcp` HTTP service — see §5.2 "Relay-free LAN variant".)

   Because the LAN leg is a raw byte stream (unlike the Hub websocket, where each WS message already carries a frame boundary), frames on it are delimited by a **4-byte big-endian length prefix** followed by the opaque `FrameCodec` wire frame: `length(4 BE) ‖ frame`. The incremental decoder (`Sources/ControlCore/Transport/FrameStream.swift`) buffers partial reads and yields complete frames, so a frame split across packets — or several frames coalesced into one read — reassembles correctly. This layer is a pure delimiter: it never inspects or alters the sealed bytes, so it adds no plaintext exposure. A length prefix over the 16 MiB cap, or a zero-length prefix, is rejected as an unrecoverable desync (the connection is torn down — the byte stream cannot resync). The 4-byte BE prefix matches the big-endian convention used elsewhere on the wire (`seq` is 8-byte BE; the room salt is raw BE bytes).

   **Status (implemented).** Both ends of the Bonjour I/O are now live: the Companion's `NWBrowser` client (`Sources/ControlPhone/Networking/LANSocketClient.swift`) and the Host's `NWListener` advertiser (`Sources/ControlCore/Mac/LANSocketServer.swift`), driven by `HostLANBridge` and wired into the Mac app (`ControlIsland/AppController.swift`). The full Host→Companion replication + Companion→Host approve/deny round-trip is exercised over a **real loopback socket** in `Tests/ControlCoreTests/LANSocketServerTests.swift` (Bonjour *discovery* itself, being mDNS-dependent, is not asserted in CI; the test connects to the bound port directly).

   Confidentiality on this leg rests on the **`FrameCodec` AES-256-GCM payload encryption** (invariant #4): every frame is sealed under `K_pair` before it touches the socket, so the LAN — like the relay — only ever sees ciphertext, and an unpaired LAN peer's frames fail `FrameCodec.open` (authentication failure, no plaintext) and are dropped. The additional **cert-pinned TLS-over-TCP wrapper** described above (self-signed cert with `K_pair`'s fingerprint in the CN, verified on both ends) — defense-in-depth for connection-level auth and traffic-analysis resistance — is a **documented follow-up**, not yet on the wire. The per-seq Host **outbox** is now implemented (`HostLANBridge`): catch-up is RESUME-driven, a reconnecting Companion's `RESUME(since=N)` replays exactly the missed delta (`seq > N`) byte-for-byte, falling back to a full snapshot for a fresh phone (`since=0`) or a gap that predates the bounded (512-frame) outbox, and a **RESET** handshake (§5.7) re-bases a Companion that outlived a Host restart so it accepts the Host's fresh-seq frames instead of dropping them as replays. Because every live event is retained in the outbox before it touches the wire, the old sub-millisecond TCP-accept→`ready` send-gap is subsumed — a live send dropped before the socket is ready is recovered on the next RESUME. One robustness item stays open: if a fresh Companion's very first RESUME is swallowed by a transport that reports "connected" a beat before it can carry bytes, catch-up leans on a short delayed re-send and the next reconnect; the deeper fix (transports awaiting true readiness) matters mainly for the Hub leg and is deferred to phase 6.

2. **Hub websocket.** Host and Companion both maintain authenticated websockets to the Hub Worker. The Worker forwards frames into the Pairing's Durable Object inbox, which streams them to the peer's websocket. This is the "always-on" path; it works regardless of network topology as long as both devices are reachable. Frames remain end-to-end encrypted; the Worker and DO are unprivileged carriers.

3. **APNs wake-up.** When the Companion has no websocket open (background, locked, or freshly rebooted) and the Host has an event the user needs to see *now*, the Host asks the Hub to send a silent APNs push (background notification with content-available flag) to the Companion. The push contains only the `pairing_id` and an event-class tag (`approval_requested`, `assistant_idle`, etc.) — no payload secrets. On receipt the Companion opens a websocket to the Hub, requests `since=<last_seq>`, and pulls down the encrypted backlog. For user-visible alerts (approval-needed) we additionally send a high-priority alert push whose visible body is generic ("control-tower needs your input") and contains no plaintext.

4. **Direct webhook nudge (free, no relay).** The $0 sibling of path 3, for a user without an Apple Developer account or a deployed Hub. When the Host has a user-wakeable event (`approval_requested` or `choice_requested`, class `0x13`) and no Companion is connected, the Host POSTs a **content-free** nudge — a generic "Reviewer 2 needs your input" — directly to a user-configured push service (default ntfy.sh; or a generic webhook). This wakes the **user**, not the app: they unlock, open Reviewer 2, and approve in the foreground (the decision still travels back E2E by `call_id`, §5.8). It mirrors path 3's contracts — same trigger ("frames waiting + no live companion"), same rate limit (§5.7), same no-payload-secrets rule — but bypasses Cloudflare entirely, the same way the §5.2 "Relay-free LAN variant" bypasses the Hub for pairing. Opt-in, off by default; the bearer-secret endpoint lives only in the Keychain. Full design: [`notify-nudge.md`](./notify-nudge.md).

Transport selection is dynamic. If LAN is healthy, frames go LAN-only and the Hub websocket is kept idle as standby. If LAN drops mid-session, frames fail over to the Hub websocket within one heartbeat (3 s). The Companion's APNs token is only used when the websocket has been disconnected for more than 10 seconds AND there is an undelivered event.

### 5.6 Multi-device model

- One Host can participate in **N** Pairings. Each is independent: own `pairing_id`, own `K_pair`, own Durable Object room, own Companion bearer token.
- A Companion typically belongs to one Pairing per Host but may participate in Pairings with multiple Hosts (e.g., a user with two Macs).
- Pairings are listed in a Host-side UI panel with a "revoke" action. Revocation deletes the Keychain entry, asks the Hub to tombstone the DO room, and tells the Companion via a last frame to drop its local state.
- No Pairing's compromise should affect another Pairing. We achieve that by (a) per-Pairing `K_pair`, (b) per-Pairing bearer tokens, (c) per-Pairing DO rooms, (d) per-Pairing APNs topic routing.
- **Remote SSH hosts reuse this exact model**, one Pairing per remote. The Mac↔remote-edge leg is its own Pairing with its own `K_pair` (`ssh-bridge.md`), terminating at the Mac Host. The Companion never pairs with a remote directly — there is no iPhone↔remote path; the Mac is the sole source of truth and re-projects remote sessions to the Companion over the Mac↔iPhone Pairing. This keeps invariant #2 (no direct iPhone↔remote routing) structural rather than enforced by policy.

### 5.7 Offline and reconnect behaviour

- Both sides keep a small **outbox** ring buffer (default 1 MiB) containing the most recent encrypted frames they have sent. Each frame carries its sequence number in its AD.
- On (re)connect, the side that just woke up sends a `RESUME pairing_id since=<last_seen_seq>` control frame. The peer replays any sealed frames from the outbox whose seq > `last_seen_seq`, then resumes normal sending.
- If the gap is larger than the outbox can cover, the peer responds `RESET need_full_sync=true` and the side that asked for resume requests a fresh snapshot of whatever state it cares about (session list, last assistant message, etc.).
- When the Host has frames waiting but no live websocket and no LAN peer, it asks the Hub to deliver an APNs wake-up (§5.5 path 3), at most one per 30 seconds per Pairing, with exponential backoff on consecutive failures. This avoids draining the Companion's battery. The free **direct webhook nudge** (§5.5 path 4) shares this exact limit — ≤1 / 30 s per Pairing with the same exponential backoff — enforced Host-side in `NudgeCoordinator` rather than in the DO.
- The Hub DO holds undelivered frames for up to 24 hours, then drops them. Drop events are logged so the Companion learns of them on next resume.

**Status (implemented — LAN + Hub legs, foreground).** The RESUME/RESET handshake above is live on both the Bonjour LAN leg and the off-LAN Hub websocket leg. The Host (`HostLANBridge`) keeps a bounded per-seq outbox of sealed frames and serves `RESUME(since=N)` by replaying exactly `seq > N`; a `since` of 0, or beyond the retained tail, falls back to a fresh ledger snapshot. When a Companion's `since` is *beyond the Host's own next seq* — the Host's seq space was re-based by a restart (a fresh `FrameLink` starts at 0) or wrapped — the Host sends `RESET` first and re-bases, so the Companion (`FrameLink.reset()`) clears its inbound high-water mark and accepts the fresh-seq snapshot instead of dropping it as a replay. The Host's Hub leg (`HostHubSocketClient`, driven by `HostLANBridge`) reuses that *one* outbox and `FrameLink` across both transports, so seq stays single-sourced no matter which leg delivered a frame. Two deliberate Host-side choices differ from the Companion's transport selector (§5.5) and are not drift: **(a)** the Host keeps the Hub leg **always-on** and fans every live frame out to *all* connected legs (the Companion de-dups by seq), rather than treating the Hub as cold standby — the Host is the server, and a Companion may be reachable only over the Hub even while the Host's own LAN looks healthy; **(b)** the Host **serves** RESUME but never **sends** one — it is the resume server, replaying from its outbox on the leg the RESUME arrived on. The Hub-mediated 24 h DO outbox and the APNs wake-up (§5.5 path 3 — for a *backgrounded/locked* Companion) remain phase 6; with the Companion app foregrounded the always-on Hub websocket carries everything, so off-LAN approve/deny works with no Apple credentials.

### 5.8 Approval semantics

Tool-call approvals are first-class. The Host emits an `APPROVAL_REQUEST` frame containing `{call_id, tool_name, summary, args_digest}`. The Companion responds with an `APPROVAL_DECISION` frame `{call_id, allow:bool, reason?:string}`. The Host's agent state machine binds the decision back to the in-progress tool call by `call_id`, not by terminal-keystroke synchronisation. We never *type the user's approval into a TUI as a workaround*.

### 5.9 Authentication of the Hub websocket

The bearer token issued in §5.2 step 8 is presented in the `Authorization` header. It is scoped to a single Pairing and a single direction (Host or Companion). It carries no privileges beyond "deliver and receive frames for this pairing_id". Tokens are routing credentials only — they carry **no** key material, and rotating one never touches `K_pair`.

**Rotation — `POST /room/:room_id/refresh-token`.** The caller authenticates with its *current* scoped token and receives a freshly minted replacement for the same side and direction: `{token, side, issued_at}`. Persisting the new token invalidates the old one immediately — the next request bearing the previous value fails the constant-time compare and is rejected with `403 forbidden`. Clients SHOULD refresh on a **30-day cadence**. The Hub stamps each token's issue time and **hard-rejects** a refresh that presents a token older than **90 days** (`401 token_too_old_repair_required`); the link must then be re-established through a fresh `/pair/open` handshake. The 90-day cap is measured on the presented token's issue time, not on wall-clock pairing age, so a regularly-rotated link lives indefinitely.

**Revocation — `POST /room/:room_id/revoke`.** Triggered from the pairing-list UI when the user removes a device link. A revoke is a deliberate teardown of the trust relationship, so it **tombstones the whole Pairing, not just the caller's side**: the Hub clears *both* side tokens, drops any registered Companion push token, sets a `revoked` tombstone, and closes any live sockets. (A one-sided revoke is intentionally *not* offered — it would leave the peer queuing frames into an outbox no one will drain.) The caller may authenticate with either side's token; the effect is identical. After revoke, every bearer-auth'd surface for that room returns `403 pairing_revoked`, and re-establishing the link requires a new `/pair/open` handshake. Revocation takes effect immediately.

### 5.10 Hub responsibilities and non-responsibilities

The Bridge Hub:

- Mints pairing codes, room IDs, and bearer tokens.
- Routes ciphertext frames between the two endpoints of a Pairing.
- Holds an outbox for offline peers (≤ 24 h).
- Issues APNs wake-ups on Host request.
- Records minimal telemetry: frame counts, transport mix, error rates. No payload bytes are logged.

The Hub does **not**:

- Hold any decryption key material.
- See or store plaintext message content.
- Allow cross-Pairing reads. The DO model gives us strict isolation by construction.
- Bridge anything to a third party.

### 5.11 Event-class taxonomy

Frames carry an `event_class` byte — the first wire byte of every frame (§5.4) and also bound into the AD — so we can route by intent without parsing the plaintext at intermediate layers. Reserved classes for v1:

| Class    | Direction        | Meaning                                           |
| -------- | ---------------- | ------------------------------------------------- |
| `0x01`   | both             | Heartbeat / RESUME / RESET control                |
| `0x10`   | Host → Companion | Assistant text delta                              |
| `0x11`   | Host → Companion | Tool-call started                                 |
| `0x12`   | Host → Companion | Tool-call result                                  |
| `0x13`   | Host → Companion | Approval requested (wake the user)                |
| `0x14`   | Host → Companion | Session ended / idle                              |
| `0x20`   | Companion → Host | User message (text + optional blob refs)          |
| `0x21`   | Companion → Host | Approval decision                                 |
| `0x22`   | Companion → Host | Cancel / interrupt current tool call              |
| `0x30`   | both             | Allow-listed host action request / response       |
| `0x40`   | both             | Blob handle (sidecar HTTP fetch)                  |

Unknown classes are dropped, not silently forwarded. The class byte is mixed into the AD so a relay cannot rewrite it.

**Reducer-event mapping (Mac↔iPhone replication leg).** The classes above were sketched against a streaming assistant model (text deltas, tool calls). The Mac↔iPhone leg actually replicates the **9-kind `ControlEvent` reducer vocabulary** (§5.3 of `protocol.md`): the Host streams session-state events down, the Companion sends user decisions back, and each side applies them through the single reducer. Those 9 kinds collapse onto the reserved classes by *intent* — the `event_class` is only a routing/telemetry hint, while the decrypted envelope carries the authoritative `kind`. The mapping (`ControlCore/Transport/ControlEventClass.swift`, kept in lockstep with this table) is:

| `ControlEvent.kind`                                                        | Class  | Direction        |
| -------------------------------------------------------------------------- | ------ | ---------------- |
| `session_started`, `activity_progressed`, `focus_updated`, `agent_metadata_merged` | `0x10` | Host → Companion |
| `approval_requested`, `choice_requested`                                   | `0x13` | Host → Companion |
| `session_completed`                                                        | `0x14` | Host → Companion |
| `approval_resolved`, `choice_resolved`                                     | `0x21` | Companion → Host |

So `0x10` is broadened from "assistant text delta" to "any Host→Companion session-state update"; `0x13` carries an approval *or* a choice prompt (both wake the user); and `0x21` carries an approval *or* a choice decision (matching the committed cross-runtime KAT, which seals an `allow_once` decision under `0x21`). In every overloaded case the envelope's `kind` disambiguates, and because the class byte is bound into the AAD a relay still cannot relabel a frame without breaking the tag.

### 5.12 Blob sidecar

Frames of class `0x40` carry only `{blob_id, mime_hint, sha256}` and a small inline preview (≤ 4 KB). The actual bytes live in a Hub-hosted blob store, addressed by `blob_id`, fetched over HTTPS with the same bearer token. The Hub treats the blob as opaque ciphertext: blob payloads are encrypted *by the sender* using `K_pair` and a fresh nonce before upload. The Hub never sees plaintext. Blobs are TTL'd at 24 h and reference-counted by `pairing_id`.

### 5.13 What we explicitly do not implement (yet)

- Group pairings (one shared room with three+ participants). The 1:1 model is enough for the launch product.
- Pairing migration when the Host is wiped. The user re-pairs.
- Post-quantum key agreement. We layer it later by versioning the HKDF `info` label.
- Arbitrary shell RPC from the Companion. Explicit non-goal; see §4.8.
- Subscription / billing state on the transport. Billing rides on a separate plane; the Bridge knows nothing about it.

---

### 5.14 Failure mode catalogue

The Bridge has a small set of well-defined failure states and a mapping of each to user-visible behaviour. We enumerate them up front so testing has concrete targets:

| Failure                                          | Detection                              | Behaviour                                                   |
| ------------------------------------------------ | -------------------------------------- | ----------------------------------------------------------- |
| Hub websocket disconnect (network blip)          | TCP RST / heartbeat miss               | Auto-reconnect with jittered backoff (2 s → 30 s, 0.5 jitter). UI shows "reconnecting" pill after 5 s. |
| Hub down (HTTP 5xx on fresh connect)             | repeated handshake failure             | Fall back to LAN-only mode if peer reachable; otherwise surface "Hub unreachable" with retry. |
| LAN peer disappears mid-session                  | TCP timeout                            | Silent transition to Hub websocket; user does not see a break unless that also fails. |
| Companion APNs token rejected                    | Hub returns invalid-token from APNs    | Mark token stale; on next Companion connect, re-register; user-visible only if alert was time-critical. |
| No usable Companion push token at wake time      | `/wake` finds no live token            | `409` with `{error, needs_reregister}`: `no_push_token_registered` (never registered) or `push_token_stale` (a prior wake hit an invalid-token signal and the Hub cleared it). The Host shows "phone not reachable"; the Companion re-arms wake via `/register-push`. |
| `K_pair` decryption failure on incoming frame    | AEAD tag mismatch                      | Drop frame, increment counter, do not crash. If three consecutive failures in 60 s, prompt user to re-pair (Keychain may be corrupt or device clock heavily skewed). |
| Pairing code claim collision (very rare)         | Hub returns conflict                   | Show "code already used"; Host re-mints automatically. |
| Bearer token expired                             | Hub returns 401 on websocket upgrade   | Silent token refresh via paired-identity proof; fall back to re-pair if refresh fails. |
| Outbox overflow during long offline window       | Sequence gap larger than buffer        | Peer responds `RESET need_full_sync=true`; Companion shows "Catching up…" while pulling fresh snapshot. |
| Clock skew > 5 min between Host and Companion    | Frame timestamps differ from local now | Warning banner; protocol still works (AEAD does not rely on time), but APNs throttling may misbehave. |

The Hub classifies an APNs response as an **invalid token** (and therefore marks the stored Companion token stale) only on HTTP `410 Unregistered` or a `reason` of `BadDeviceToken` / `DeviceTokenNotForTopic`. Transient `5xx` / throttling responses leave the token intact — those are retryable, not stale. The Hub matches on the APNs `reason` and status only; it never reads or logs the device-token body.

### 5.15 Telemetry posture

The Hub records, per Pairing, only:

- Frame counts by `event_class` (no payload sizes beyond order-of-magnitude buckets).
- Connection lifecycle events (connect, disconnect, resume requests with seq-gap size).
- Transport-mix histogram (LAN / Hub / APNs share over the last 24 h).
- APNs delivery success/failure (success rate only; no token bodies).

The Hub records, per protocol error class:

- Counts and last-seen timestamps.

The Hub does not record:

- Plaintext message content (impossible by construction).
- IP addresses beyond what Cloudflare's edge needs for routing.
- Any cross-Pairing correlation IDs.
- Sender/receiver device fingerprints.

A user-facing "what does the Hub see about me" page renders the per-Pairing telemetry on demand, signed by a Hub-side audit key so it cannot be silently revised.

## 6. Open questions

1. **Bonjour discoverability across VPN / corporate Wi-Fi.** Many enterprise networks disable mDNS reflection. We should measure how often the LAN path is actually available before promising it as the fast lane.

2. **iOS background socket lifecycle.** The Companion cannot keep a websocket alive indefinitely while backgrounded. Do we accept a 30-second-to-3-minute wake latency via silent APNs, or do we want a `BackgroundTasks` periodic ping? The latter is unreliable on modern iOS.

3. **Pairing-code entropy.** Six decimal digits = ~20 bits. With a five-minute TTL and Hub-side rate limiting (e.g., 5 failed claims = lockout), this is enough. But should we bump to eight digits for users in shared environments? Open product question.

4. **Fingerprint format.** Emoji is friendlier than hex but harder to read aloud on a phone call. Three short English words (BIP-39 style) is portable but English-only. Need a localisation decision.

5. **What happens if the Companion is restored from an iCloud backup?** Keychain items with `ThisDeviceOnly` accessibility do not migrate. We should detect this on first launch after restore and trigger forced re-pairing rather than presenting a broken state.

6. **Web-based Companion.** Several users have asked for a browser-based control surface. The Bridge transport scheme has nothing iOS-specific in it, but the APNs path obviously does not apply. We'd add WebPush as a parallel wake path.

7. **Audit log.** Should the Host keep a local, signed log of which Companion approved which tool call? Useful for forensics; adds complexity. Probably yes, locally only.

8. **Self-hosted Hub.** Can a user point their Host at a self-hosted Worker-equivalent? Architecturally yes — the Hub interface is small (six HTTP routes plus the websocket). We should publish the Hub protocol spec so this stays a real option.

9. **Rate limiting on `/pair/claim`.** Necessary to defend against brute-forcing the six-digit code window. Need a concrete rule: probably max 5 attempts per Hub-issued code per IP per minute, plus a global per-Hub cap.

10. **Cert-pinned LAN TLS UX.** When `K_pair` rotates after a re-pair, the pinned cert fingerprint changes. We need a clean way for the Companion to drop the old pin without prompting.

---
