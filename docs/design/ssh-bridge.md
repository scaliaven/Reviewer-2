# Reviewer 2 — Remote SSH Bridge Design Memo

Status: draft v0
Author: control-tower core
Last updated: 2026-05-31

---

## 1. Scope

This memo proposes the architecture for control-tower's remote-host bridge —
the component that surfaces a Claude Code session running on a Linux box or a
second Mac inside the local control-tower app on the user's primary Mac. It
draws on the prior-art OSS project open-vibe-island as a reference point,
explicitly extracts ideas worth borrowing, calls out the ones we deliberately
reject, and finishes with a concrete proposal.

---

## 2. What open-vibe-island does

### 2.1 Headline architecture

open-vibe-island's remote story is intentionally minimal. It does **not** run
a daemon on the remote machine, does **not** open an outbound network
connection from the remote, and does **not** rely on any custom transport.
Instead it leans entirely on a stock OpenSSH primitive — `RemoteForward` of a
Unix domain socket — and reuses the same local hook protocol that already
works for native macOS sessions.

The shape is documented in `open-vibe-island/docs/ssh-setup.md` and can be
summarised as:

1. The user's Mac runs the same app socket it always runs, exposing a Unix
   domain socket at a UID-scoped path (default: `/tmp/open-island-<uid>.sock`,
   plus a stable per-user location under `~/Library/Application Support`).
   See `Sources/OpenIslandCore/BridgeTransport.swift` (`BridgeSocketLocation`)
   and `Sources/OpenIslandCore/BridgeServer.swift` (`bindListener`).
2. Before SSHing in, the user adds a `RemoteForward
   /tmp/open-island-<uid>.sock /tmp/open-island-<uid>.sock` line to their
   `~/.ssh/config`. OpenSSH, on session establishment, creates a Unix socket
   on the remote that is wired by sshd back to the matching socket on the
   Mac.
3. On the remote, Claude Code is configured to invoke a small Python script —
   `scripts/open-island-hooks.py` — for every hook event. That script opens
   the forwarded Unix socket, writes a single JSON line containing the hook
   payload, blocks waiting for an optional response, then prints the
   response (if any) to stdout in the format Claude expects.
4. The app process treats the connection identically to a local hook
   invocation — it has no concept of "this client is remote" beyond a single
   boolean flag on the inbound payload (`remote: true` in
   `Sources/OpenIslandCore/ClaudeHooks.swift`, surfaced as `isRemote` on
   `AgentSession` in `Sources/OpenIslandCore/AgentSession.swift`).

So the whole "remote" feature is, architecturally, a *transport substitution*
performed entirely by OpenSSH itself. The application stack is unchanged.

### 2.2 What lives on the remote, and how it gets there

A single Python 3.6+ file (~290 lines), copied via `scp` by
`scripts/remote-setup.sh`. There is no compiled binary, no package, no
service, no init script, no PID file, no log file. The same script also
edits `~/.claude/settings.json` on the remote to wire each Claude hook event
to the same Python entry point with `--source claude`.

Distribution model: the user runs `./scripts/remote-setup.sh user@host` from
a local checkout of the open-vibe-island repo. There is no curl-bootstrap,
no signed installer, no version pin — the script that gets shipped is
whatever happens to be in the local working tree.

### 2.3 Transport between remote and Mac

- The wire format is newline-delimited JSON. See the codec contract in
  `Sources/OpenIslandCore/BridgeTransport.swift` and the parser in
  `BridgeServer.readAvailableData`.
- The transport is a Unix domain socket on *both* sides — OpenSSH glues them
  together. There is no TCP, no WebSocket, no custom framing.
- All traffic is therefore tunnelled inside the existing SSH channel, with no
  additional auth, no additional crypto, no additional certificate pinning.
- The hook process is short-lived: open socket, write one envelope, read one
  envelope, close. It is not a long-lived daemon.

### 2.4 Failure model

- **Fail-open is explicit and absolute.** Both the Swift CLI and the Python
  shim wrap their entire body in a catch-all that swallows every exception
  and exits without writing to stdout. See `OpenIslandHooks/OpenIslandHooksCLI.swift`
  and the `except Exception: pass` in `scripts/open-island-hooks.py`. The
  documented invariant in `open-vibe-island/CLAUDE.md` is: "Hooks **fail
  open** — if app/bridge is down, the agent runs unchanged."
- There is no reconnect logic because there is no persistent connection.
  Every hook is a fresh socket dial.
- There is no heartbeat. The remote has no way to know whether the Mac app
  is up until it tries to send something.
- Timeouts are per-hook and asymmetric: 45 seconds for normal events, 24
  hours for `PermissionRequest`. See `OpenIslandHooksCLI.swift:6` and the
  same constants in the Python shim.
- The known reconnect failure mode — stale Unix socket files after a dropped
  SSH session — is pushed onto sshd config (`StreamLocalBindUnlink yes`) and
  documented as a prerequisite. open-vibe-island does no cleanup itself.
- UID-mismatch handling between local and remote Macs is also pushed onto
  the user, via an environment-variable override (`OPEN_ISLAND_SOCKET_PATH`).

### 2.5 Approve/deny round-trip

The hook process blocks on `recv()` of the Unix socket until the Mac sends
a response envelope. For a `PermissionRequest`, that wait has a 24-hour
timeout. The Mac side keeps a `pendingClaudeInteractions` map keyed by
session ID; when the user taps Allow or Deny in the UI, the app emits a
`resolvePermission` command which lands in
`BridgeServer.resolvePendingClaudeInteraction` and dispatches a directive
back down the same TCP-stream-over-SSH channel to the still-blocked hook
process. The hook prints that directive to stdout in Claude's expected
JSON shape and exits.

Key consequence: while the user is thinking about whether to approve a
write, an actual Python process is parked on the remote machine, holding
an open socket FD that's tunnelled through an SSH channel that's tunnelled
into a Unix socket on the Mac. If any link in that chain drops, the
approval is silently lost and the agent eventually times out.

### 2.6 Pairing / auth model

There is none beyond SSH itself. Trust on the remote is established by
"you have shell access via SSH, therefore you are trusted." There is no
device pairing, no key exchange, no per-remote token, no allowlist. The
Mac app trusts every byte that arrives on its Unix socket, regardless of
whether it came from a local hook, a forwarded-from-SSH hook, or
`nc -U` from another terminal pane on the same machine.

The implicit assumption is: anyone who can write to a UID-scoped socket
in `/tmp` on your Mac is already you.

---

## 3. Architectural choices worth borrowing

We do not need to mirror open-vibe-island's transport, but several of its
*decisions* are sound and we should keep them.

### 3.1 Fail-open as a hard invariant

The hook process must never block the agent. If the bridge listener is
gone, the network is gone, the relay is gone, or the user's Mac is asleep,
the worst outcome is that the user does not see the session in
control-tower — not that Claude Code hangs. open-vibe-island enforces this
with a top-level swallow-all in the Python script and the Swift CLI. We
should do the same, and additionally cap the fail-open wait at a much
shorter budget (see §5.5) than open-vibe-island's hook-process default of
"however long the OS takes to fail a Unix socket dial."

### 3.2 NDJSON over a single bidirectional stream

Newline-delimited JSON envelopes are easy to debug (a single `socat` or
`websocat` session and a human can read the protocol), trivial to extend
(add a field, old peers ignore it), and avoid the entire class of partial-
frame bugs that come with binary framing. open-vibe-island's protocol is
versioned via a `BridgeHello` envelope sent on accept — we should do the
equivalent.

### 3.3 Per-event-class timeout, not a single global timeout

open-vibe-island distinguishes between "must respond fast or the user
notices a stall" (45 s) and "this is a permission prompt and the user
might be in a meeting" (24 h). Treating these as the same timeout would
either drop approvals or make every hook feel slow. We should preserve
the split and tune the numbers separately.

### 3.4 A tiny enrichment step on the hook side

The Python shim in open-vibe-island inspects environment variables to
infer the terminal app, the TTY, and a session ID before sending the
payload upward (`infer_terminal_app`, `current_tty` in
`scripts/open-island-hooks.py`). This is cheap, runs out of process, and
captures information that would be much harder to reconstruct after the
fact from the Mac side. We should do this too, in our daemon, even though
the use cases differ (we care less about terminal jump-back, more about
git branch, cwd, and any container metadata).

### 3.5 A "this is remote" flag on the payload

A single boolean on the inbound event (open-vibe-island's
`payload["remote"] = True`) makes it easy for the UI to disambiguate
local versus remote sessions without inventing a separate transport
identity model. We should propagate the same kind of flag, and additionally
include a stable remote identifier so multiple remotes can coexist.

### 3.6 Hooks are configured per-agent in the agent's own config file

open-vibe-island writes Claude hook entries into `~/.claude/settings.json`
(both locally via `ClaudeHookInstaller.swift` and on the remote via the
inline Python in `scripts/remote-setup.sh`). This is the right anchor
point — it survives Claude updates, it is the documented contract, and it
gives the user one obvious place to revert. We should follow the same
pattern.

### 3.7 Surface-level decoupling between transport and reducer

In open-vibe-island, the bridge server is a transport — it parses
envelopes and forwards them as `AgentEvent`s into a pure reducer
(`SessionState.apply`). The reducer has no concept of "where did this
event come from." This is exactly the invariant control-tower's plan
already commits to (one reducer in `ControlCore`), and the open-vibe-island
implementation is a good existence proof.

---

## 4. Architectural choices we deliberately reject

### 4.1 RemoteForward of a Unix socket as the transport

This is the single biggest design decision in open-vibe-island's remote
story, and we are not borrowing it. Reasons:

- **It does not work off-LAN without the user already SSHed in.** The
  user has to be at a shell session on the remote, with the forward
  active, *before* any event will reach the Mac. control-tower's product
  promise — see `plan.md` §0 — is that the iPhone can approve a hook
  fired by a remote agent while the user is not in front of either
  machine. SSH-as-transport breaks that promise.
- **It requires sshd reconfiguration on the remote host.** open-vibe-island
  documents `StreamLocalBindUnlink yes` as a prerequisite. Asking users to
  edit `/etc/ssh/sshd_config` on shared infrastructure is a non-starter
  for any audience beyond power users with root.
- **It silently fails on dropped SSH sessions.** A `mosh`-style flaky link
  or a laptop lid close drops the forward and there is no surfaced
  reconnect path.
- **UID-mismatch handling is manual.** For Mac-to-Mac, the user has to
  read three paragraphs of docs about exporting environment variables.
- **It cannot survive the Mac waking up after the remote daemon has
  already started a permission prompt.** There is no relay, no store-
  and-forward, no APNs path.

### 4.2 No persistent daemon on the remote

open-vibe-island spawns a fresh short-lived hook process per event and
never runs anything continuously on the remote. This is elegant when SSH
is the transport, but it forecloses on:

- pre-aggregating events that fire in rapid succession,
- holding open a single multiplexed connection to the relay,
- noticing that the agent has been silent for N minutes and surfacing
  that fact,
- giving the iPhone a "remote is healthy" signal independent of "an event
  just fired."

We want a long-lived process on the remote. See §5.2.

### 4.3 `scp`-deployed Python file with no version pin and no signature

`scripts/remote-setup.sh` copies whatever happens to be in the local repo
checkout. No SHA, no signature, no version metadata, no upgrade path. For
a project distributed via GitHub clone, that is reasonable. For a project
that ships an installer to non-developer users, it is not.

### 4.4 "Trust anything that can write to the Unix socket"

open-vibe-island has no per-remote authentication. Any process on the
remote box can `nc -U /tmp/open-island-*.sock` and impersonate Claude
Code. On a single-user dev laptop this is fine. On a shared dev host or
inside a multi-tenant container, it is not. We need per-remote keys.

### 4.5 24-hour blocking process on the remote

Holding a Python process and an open FD for 24 hours per permission
prompt is functionally correct but operationally fragile — any
intermediate hop (the SSH channel, the remote process supervisor,
container OOM) breaks the prompt silently. The design should not depend
on a single long-running TCP/Unix-socket connection surviving for the
worst-case approval interval.

---

## 5. Our design for control-tower's SSH bridge

The naming below is deliberately non-overlapping with open-vibe-island's
types. We use "edge agent" for the long-lived process on the remote,
"site key" for the per-remote credential, and "uplink channel" for the
outbound connection.

### 5.1 Transport

Outbound WebSocket from the remote edge agent to the control-tower relay.
The relay routes by a session-scoped identifier into a Durable Object
that holds the Mac's authoritative inbox; the Mac in turn maintains its
own outbound WebSocket to that Durable Object. There is one logical
duplex channel per (Mac, remote) pair, multiplexed across many sessions
via an envelope-level routing key.

Rationale:

- Outbound-only firewall traversal. Most remote hosts can dial `:443`
  outbound and cannot accept inbound.
- Symmetric with the Mac↔iPhone WAN path (see `plan.md` §2 — both legs
  are WebSocket via relay). One transport implementation, one set of
  reconnect semantics, one observability surface.
- Survives the Mac sleeping. Events accumulate at the Durable Object;
  APNs wakes the Mac (or the iPhone, if the Mac is wedged) and the
  events drain.
- Survives the user not being SSHed in. The edge agent does not need an
  SSH session; it dials the relay on boot via systemd / launchd.

Wire format: NDJSON envelopes (borrowed from §3.2) with the same
hello-handshake-then-versioned-commands shape that open-vibe-island uses
for its local socket, but tagged with routing metadata for the Durable
Object's fan-out logic. End-to-end-encrypted payloads — the relay sees
ciphertext, per `plan.md` §2 hard invariant 4.

### 5.2 Component layout on the remote

Two pieces, both Python 3.8+ (zero-toolchain — no native build, no Go
runtime, no Node), packaged as a single tarball:

1. **Edge agent** — a long-running process. One per remote host, started
   by the user at install time as either a `launchd` agent (macOS
   remotes), a `systemd --user` unit (Linux remotes with systemd), or a
   plain `nohup` fallback. Holds one persistent uplink to the relay,
   handles reconnect, holds the site key, exposes a tiny Unix domain
   socket at `$XDG_RUNTIME_DIR/control-tower-edge.sock` (or
   `~/.control-tower/edge.sock` if no XDG runtime dir).
2. **Hook shim** — a ~150-line Python script the agent processes invoke.
   It reads stdin, writes a single envelope to the edge agent's local
   Unix socket, blocks waiting for a directive or a fail-open timeout,
   prints the directive, exits. Crucially it talks to the *local* edge
   agent, not directly to the relay. This means:
   - The hook does not need to know the site key.
   - The hook can fail open in milliseconds if the local socket is
     missing — without doing any network I/O.
   - The agent can batch, pre-aggregate, and heartbeat independently of
     hook firings.

This is a deliberate split that open-vibe-island does not make. They use
the same Python script for both roles, because their transport is SSH and
there is nothing for a daemon to do.

### 5.3 Install model

`curl https://install.control-tower.example/edge.sh | sh`, where:

- The script is served from a control-tower-controlled domain over HTTPS
  with HSTS preload.
- The script does nothing except fetch a versioned tarball
  (`edge-v<semver>.tar.gz`) and a detached signature (`edge-v<semver>.tar.gz.sig`).
- The script verifies the tarball against a hash baked into the script
  itself (so the script is self-contained — if the script is intact, the
  install is intact; the user only has to trust the URL once).
- The tarball unpacks to `~/.control-tower/edge/<version>/`, with a
  `current` symlink for the active version.
- After unpack, the script registers either a launchd plist or a systemd
  user unit, depending on the platform.
- The script does **not** write to `/etc`, does **not** require root,
  and does **not** modify `sshd_config`. Everything is per-user.
- Re-runs are idempotent. The script detects an existing install and
  prompts for upgrade rather than overwriting silently.

Pairing happens out of band, in a separate step described in §5.4 — the
install script alone does not put the remote in a trusted state.

We deliberately do not use the "scp the script from a local checkout"
approach in `scripts/remote-setup.sh`. It works for developers, but does
not scale to users who do not have a local clone.

### 5.4 Pairing / auth model

Per-remote, asymmetric, user-mediated.

1. On the Mac, the user opens control-tower → Remotes → Add Remote. The
   Mac generates an X25519 keypair, names it after the remote, and
   stashes the secret half in the macOS Keychain under a control-tower
   service prefix. The public half plus a one-time pairing code is
   rendered as a QR + a short string.
2. On the remote, after `curl | sh` has put the edge agent in place, the
   user runs `control-tower-edge pair <pairing-code>`. The edge agent
   uses the pairing code (a short-lived bearer token) to authenticate
   *once* to the relay, retrieve the Mac's public key, generate its own
   X25519 keypair, and post its public key back. The site secret is
   written to a 0600-mode file under `~/.control-tower/edge/keys/`.
3. From that point on every message between the edge agent and the Mac
   is encrypted under a shared symmetric key derived from the two long-
   lived X25519 keys (X25519 → HKDF-SHA256 → **AES-256-GCM** frames). The
   pairing code is single-use and short-lived (5 minutes); after pairing
   it is discarded.

   The frame cipher is **AES-256-GCM**, unified with the Mac↔iPhone leg in
   `pairing.md` §5.4. This is a deliberate departure from the prior-art
   reference (open-vibe-island used no E2E cipher at all on this leg, and an
   earlier draft of this memo floated ChaCha20-Poly1305): control-tower uses
   a single shared frame format and a single AEAD across every leg — iOS
   Companion, Mac Host, and the remote edge daemon — so one byte-compatible
   `FrameCodec` / `controlbridge.crypto` implementation serves all of them.
   The canonical frame layout and AAD construction are specified in
   `pairing.md` §5.4 / §5.11.

   Dependency decision: the edge agent's Python crypto is the PyPI
   `cryptography` package (X25519 + HKDF-SHA256 + AES-256-GCM) plus
   `websockets` for the uplink, rather than a vendored implementation. Both
   ship prebuilt manylinux / macOS wheels, so install on a remote host stays
   compiler-free and Rust-toolchain-free, preserving the no-native-build goal
   in §5.2.
4. The Mac side stores the (remote name, remote pubkey) pair in a JSON
   index alongside the Keychain secret. A user-visible Remotes screen
   lists every paired remote and supports revocation. Revocation is a
   pure Mac-side operation — the Mac stops decrypting frames from that
   remote — so revoking does not require network access to the remote.

What this buys us, that open-vibe-island does not have:

- A second process on the remote (or a malicious actor with shell access
  but no key) cannot impersonate Claude Code to control-tower.
- The relay never sees plaintext.
- The user has a sensible mental model: each remote has a name and a
  status, and can be individually trusted, renamed, or revoked.

#### 5.4.1 Concrete edge-side handshake, persistence, and uplink URL

The points below are pinned by the Python edge implementation
(`remote-bridge/controlbridge/pairing.py` + `uplink.py`) and must stay in
sync with it.

**Topology (one Pairing per remote).** Each remote edge daemon pairs with
the **Mac Host**, not with the iPhone — there is no direct iPhone↔remote
path (§5.1). In the Bridge Hub's room model a Pairing has exactly two legs,
`host` and `companion` (pairing.md §5.2). The **Mac is the `host` leg; the
edge occupies the `companion` leg** of the room socket: it presents the
companion bearer token and, at the crypto layer, *receives* `Host→Companion`
(`0x01`) frames and *sends* `Companion→Host` (`0x02`) frames (crypto.py
direction bytes). The Mac re-projects a remote's events down to the actual
iPhone Companion; the edge never talks to the iPhone.

**Key derivation (byte-compatible with the Swift Host).** The edge generates
an X25519 keypair, computes `X25519(edge_secret, host_pubkey)`, and derives
`K_pair = HKDF-SHA256(IKM=shared, salt=room_id RAW 16 bytes, info="control-
tower v1 pair", L=32)` — identical to pairing.md §5.3. The fingerprint
`SHA256(K_pair ‖ room_id)[0:6]` is surfaced for the operator to compare with
the Mac screen; a supplied `expected_fingerprint` that disagrees aborts the
pairing and persists nothing (MITM guard, pairing.md §5.2 step 6-7).

**Persistence (per-remote, no root, no Keychain).** Linux remotes have no
uniform secret store, so the edge persists the pairing to a **`0600`-mode
JSON file** in a **`0700` directory** at
`~/.control-tower/edge/keys/site.json` (the path the daemon reads at boot).
The write is atomic (temp file `fchmod`'d to `0600` *before* `os.replace`)
so the secret is never briefly world-readable and a crashed write never
leaves a half-written key. The on-disk shape is:

```json
{
  "schema": 1,
  "pairing_id": "<uuid>",
  "role": "companion",
  "room_id": "<32 hex chars = 16 raw bytes>",
  "k_pair": "<64 hex>",
  "peer_pubkey": "<64 hex = Mac host pubkey>",
  "edge_secret": "<64 hex = edge X25519 secret>",
  "fingerprint": "<12 hex = 6 bytes>",
  "bearer_token": "<hub token | null>"
}
```

`K_pair` and `edge_secret` are secrets; the `0600` file is the trust root on
the remote. (PHASE-2: wrap under libsecret / OS keyring where available.)

**Uplink URL (the real relay route).** The persistent uplink targets the
Pairing-room socket **`GET <relay_base>/room/<room_id>/socket`** with
`Authorization: Bearer <companion_token>` — this is the actual route in
`relay/src/worker.ts`. The earlier placeholder `/edge/v1` had no handler and
is retired. `CONTROL_TOWER_RELAY_URL` (default
`wss://relay.control-tower.example`) is now the **scheme+host base only**;
the per-room path is composed at connect time.

**RESUME / RESET on reconnect (§5.7, pairing.md §5.7).** Control frames ride
the same socket as **JSON text** (the Hub distinguishes them from ciphertext
by WS frame type). On every (re)connect the edge sends
`{"kind":"resume","since":<last_inbound_seq>}`; the Hub replays outbox frames
with `seq > since`. If the gap exceeds the Hub outbox the Hub answers
`{"kind":"reset","need_full_sync":true,...}` and the edge resets its inbound
resume cursor to 0 (and, at the app layer, pulls a fresh snapshot). The
inbound seq is read from wire-frame bytes 1..8 (BE) *without* decrypting.

**Reconnect backoff (§5.5).** Jittered exponential: `RECONNECT_INITIAL_S`
(1 s) doubling to `RECONNECT_MAX_S` (60 s), each delay scaled by a uniform
±0.5 jitter and clamped to the cap, reset to the floor after the first
successful inbound frame.

**Fail-open is preserved.** The uplink is fully decoupled from the local
hook loopback: the Unix socket the hook talks to is owned by the daemon's
`serve()` accept loop and never awaits the uplink, so a wedged or absent
relay never blocks a hook (§5.5 row 1).

### 5.5 Failure model

Fail-open budgets, in priority order:

| Layer | Budget | Behaviour after budget |
|---|---|---|
| Hook → local edge-agent Unix socket | 200 ms to connect, 1 s to write | Print nothing to stdout, exit 0. Agent continues. |
| Local edge-agent → relay uplink | 5 s wait for ack | Hook exits 0 with no directive. Event is dropped at the edge. |
| Permission round-trip (relay → Mac → user → relay → edge → hook) | 24 h wallclock soft limit | Edge agent surfaces a "permission stale" event upward and tells the still-blocked hook to deny. |
| Heartbeat (edge → relay) | 30 s send, 90 s declare dead | Relay marks the remote offline; Mac surfaces a banner. |
| Reconnect (edge → relay) | Exponential backoff: 1s, 2s, 4s, 8s, … capped at 60s | Jittered. Reset to 1s on a successful round-trip. |

Notable differences from open-vibe-island:

- The 5-second cap on "edge agent → relay" means hooks fail open within
  five seconds even when the network is wedged. open-vibe-island's
  equivalent budget is bounded only by the OS's socket dial timeout —
  effectively dozens of seconds.
- We keep open-vibe-island's 24-hour ceiling on permission prompts
  (people *do* leave the room), but we do it by parking the *prompt
  state* at the relay, not by holding a 24-hour-blocked Python process
  on the remote. The hook is decoupled from the prompt: when the user
  finally taps Allow, the edge agent receives a directive and pushes it
  to the hook's local socket. If the original hook process has already
  timed out and exited, the edge agent records the resolution but takes
  no further action (the agent has moved on; trying to interject would
  be worse than dropping the directive).
- Heartbeats let the Mac UI show "remote went idle 3 minutes ago" — a
  signal open-vibe-island cannot produce.

### 5.6 Permission round-trip flow

```
remote host                             relay                       Mac                    iPhone
-----------                             -----                       ---                    ------
[claude]                                                          
  ├ fires hook                                                                                    
  ▼                                                                                                
[hook shim]                                                                                       
  ├ stdin: hook payload                                                                            
  ├ connects to /run/.../edge.sock                                                                 
  ├ writes ENVELOPE{hook, pending=true}                                                            
  └ blocks on read, 24h ceiling                                                                    
       │                                                                                            
[edge agent]                                                                                       
  ├ wraps in E2E frame                                                                              
  ├ sends over uplink                ─────▶                                                        
                                          [DO]                                                     
                                          ├ stores pending interaction                             
                                          ├ forwards to Mac          ─────▶                       
                                                                          [control-tower app]      
                                                                          ├ reduces into state     
                                                                          ├ surfaces permission card
                                                                          │                        
                                                                          ├ if Mac is asleep:      
                                                                          │   relay triggers APNs  
                                                                          │   to iPhone     ─────▶ 
                                                                          │                  [iOS app]
                                                                          │                  ├ shows
                                                                          │                  │ Live
                                                                          │                  │ Activity
                                                                          │                  ├ user
                                                                          │                  │ taps Allow
                                                                          │                  ◀───── 
                                                                          │   iPhone sends decision
                                                                          │   back via relay,      
                                                                          │   relay forwards to Mac
                                                                          │   for reducer parity   
                                                                          │                        
                                                                          ◀ user (or iPhone) decides
                                          ◀ Mac emits resolvePermission                            
                                          ├ records resolution                                     
                                          └ forwards to edge          ─────▶                       
[edge agent]                                                                                       
  ├ matches by session+correlation id                                                              
  ├ writes ENVELOPE{directive=allow|deny} to local socket                                          
  ▼                                                                                                
[hook shim]                                                                                       
  ├ unblocks                                                                                       
  ├ formats directive in Claude's expected stdout shape                                            
  ├ prints to stdout, exits 0                                                                      
  ▼                                                                                                
[claude] continues or aborts                                                                       
```

The two important invariants in this flow:

- The reducer on the Mac is the only place state changes. The relay is a
  blind forwarder; the iPhone runs the same reducer (per `plan.md` §2)
  and round-trips its decision through the Mac so both devices converge
  on identical state. The remote is downstream of the reducer in every
  direction.
- The "blocked Python process" is replaced by a "parked envelope at the
  Durable Object plus a hook that is blocked on a local Unix socket."
  Either side can disconnect and reconnect without losing the pending
  interaction, as long as the edge agent's local socket survives.

**Wire content of the edge↔Mac leg (implemented).** The frames the edge seals
to the Mac are not a bespoke remote protocol — they carry the **same
`ControlEvent` vocabulary the iPhone leg uses** (protocol.md §5.3), wrapped in
a v1 `event` envelope, so the Mac's one reducer ingests a remote session
identically to a local one and re-projects it to the iPhone with no
translation. The edge is the `companion` leg of its Pairing with the Mac
(`host`); concretely:

- **edge → Mac** seals `COMPANION_TO_HOST` (0x02) frames for the remote
  agent's events (`session_started`, then `approval_requested` from a
  PermissionRequest hook). Event-class bytes follow the §5.11 mapping
  (`controlbridge.forward.event_class_for_kind`, byte-identical to Swift's
  `ControlEventClass`): `0x10` state, `0x13` approval/choice request.
- **Mac → edge** seals `HOST_TO_COMPANION` (0x01) frames for the resolved
  decision (`approval_resolved`, class `0x21`); the edge opens it and the hook
  shim renders the directive in Claude's expected stdout shape.

The edge turns a Claude hook into one of those `ControlEvent`s with
`controlbridge.hookmap` (the Python mirror of the Mac's `ControlCore/Mac`
`HookEventMapper`), then seals it with `controlbridge.forward.FrameForwarder`;
the Mac opens it with `ControlCore.FrameLink`. The daemon's send/receive
surface is `hookmap.seal_hook(forwarder, …)` → `uplink.enqueue` and
`hookmap.directive_from_frame(forwarder, frame)`. Same seq discipline, replay
guard, and direction binding on both ends. Cross-runtime fidelity is pinned by
a vector sealed on the Python edge and opened by the Swift `FrameLink`
(`RemoteEdgeIngestKATTests` ↔ the `test_forward` / `test_kat_interop` suites):
a remote `rm -rf node_modules/` approval lands in the Mac ledger byte-for-byte.
What remains a `# PHASE-2` step is wiring `FrameForwarder` into the live
`Uplink` send/recv loop and the blocked local hook socket — that needs a
reachable relay.

### 5.7 What we still keep from open-vibe-island, concretely

- A small NDJSON hello envelope on connect for protocol-version
  negotiation (their `BridgeHello` analogue — we will call it something
  else, but the shape is the same).
- The `remote: true` (analogue) marker on payloads, augmented with a
  remote-name field so the UI can label sessions with their origin host.
- Per-hook-event timeout asymmetry (interactive prompts allowed to wait
  far longer than fire-and-forget events).
- Environment-variable-based enrichment of the hook payload at the hook
  process, before the event leaves the remote.
- A single inline-editable hooks config file per agent, written by an
  installer with a "remove" verb, so the user can revert cleanly.

---

## 6. Open questions

1. **Hook discovery across agents.** open-vibe-island handles Claude,
   Codex, Cursor, Gemini, Kimi, OpenCode, etc., each with its own hooks
   file. v1 of control-tower is Claude-only (per `plan.md`), but the
   edge-agent's local socket protocol should anticipate multi-agent
   without locking in Claude semantics. Question: do we copy the
   per-agent enum approach from open-vibe-island, or do we generalise
   earlier?
2. **Single-binary vs. two-process layout on the remote.** §5.2 splits
   the edge agent from the hook shim. The alternative is to merge them
   and accept the loss of pre-aggregation. The tradeoff is
   operational complexity (two things to install, one of which is a
   daemon) versus protocol cleanliness. Lean toward two-process, but
   want a v0 prototype before committing.
3. **Pairing code distribution.** §5.4 has the user type a code on the
   remote. If the remote is headless and the user is on a phone, that is
   awkward. Should we support an alternative "the Mac generates the
   site key and the user `scp`s a single bootstrap file to the remote"
   flow? It is less secure (the file is a long-lived secret in transit)
   but more convenient.
4. **Relay-side persistence guarantees.** §5.6 implies the Durable
   Object holds pending interactions across Mac disconnects. How long?
   What is the recovery story if the DO is restarted mid-prompt? open-
   vibe-island has no equivalent because their state is purely in
   process memory on the blocked hook — but we are taking on persistent
   state on someone else's infrastructure, and need to spec the
   durability contract.
5. **Container and ephemeral-host story.** open-vibe-island sidesteps
   this by being SSH-only. A real edge agent might want to run inside a
   short-lived container; what is the install flow for "every time my
   devcontainer starts, control-tower should automatically attach
   without re-pairing"? This is plausibly a fingerprint-the-image +
   per-image site key model, but it needs its own design pass.
6. **Revocation propagation.** §5.4 treats Mac-side revocation as
   sufficient because the Mac will stop decrypting. But a remote that
   has been revoked can still spam the relay, and a sophisticated
   attacker could fill the Durable Object's inbox. We probably want a
   relay-side revocation list, not just a client-side one. This is a
   relay design question and is out of scope for this memo, but flagged
   here for the relay spec.
7. **First-class jump-back across SSH.** open-vibe-island's terminal
   jump-back works for local terminals only — the remote hook
   contributes TTY and terminal-app hints but the AppleScript / window-
   targeting logic obviously cannot reach across SSH. Question: do we
   want a "jump into the SSH session that fired this hook" feature in
   v1, and if so, do we lean on the user's preferred terminal multiplexer
   (tmux session attach) or do we punt? Punting is the v1 default.

---

## 7. References

Source files in open-vibe-island we drew on, for traceability:

- `open-vibe-island/docs/ssh-setup.md` — user-facing setup story.
- `open-vibe-island/docs/architecture.md` — system shape, fail-open
  invariant, transport contract.
- `open-vibe-island/scripts/open-island-hooks.py` — Python hook client,
  enrichment, fail-open behaviour.
- `open-vibe-island/scripts/remote-setup.sh` — `scp` + JSON-merge install
  flow, sshd prerequisites.
- `open-vibe-island/Sources/OpenIslandCore/BridgeTransport.swift` —
  socket location strategy, command/response envelope shape, hello
  handshake.
- `open-vibe-island/Sources/OpenIslandCore/BridgeServer.swift` —
  pending-interaction map, per-session resolution, blocking semantics.
- `open-vibe-island/Sources/OpenIslandHooks/OpenIslandHooksCLI.swift` —
  per-event-class timeout split, fail-open swallow.
- `open-vibe-island/Sources/OpenIslandCore/ClaudeHooks.swift` —
  the `remote: bool` payload field surfaced by the Python shim.
- `open-vibe-island/Sources/OpenIslandCore/AgentSession.swift` —
  `isRemote` flag on session state.
- `open-vibe-island/CLAUDE.md` — the project's stated invariants
  (fail-open, single reducer, local-first).
