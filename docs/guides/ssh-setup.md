# Connect a remote SSH session to Reviewer 2

> **Goal:** a Claude Code session running on another machine (an HPC login node, a
> cloud VM, a second laptop) shows up in your Mac's Reviewer 2 island, and you
> approve/deny its permission prompts from your Mac — over a plain SSH tunnel, no
> relay, no extra account.

This is the **local-first, works-today** path. It needs you to be SSH'd into the
remote (the tunnel only exists while an SSH session is up). The off-LAN path that
works *without* an SSH session — your phone approving a remote prompt while you're
away from both machines — is the relay design in
[`../design/ssh-bridge.md`](../design/ssh-bridge.md) §5 and is not deployed yet.

**Three steps, each with a ✅ check so you know it worked before moving on:**

1. [Forward the socket](#step-1--forward-the-socket-on-your-mac) — on your Mac (`~/.ssh/config`).
2. [Install the hook](#step-2--install-the-hook-on-the-remote) — on the remote (one file + `~/.claude/settings.json`).
3. [Plug in the cable](#step-3--plug-in-the-cable-and-use-it) — open one SSH session and run `claude`.

---

## Which path? Tunnel today vs. tunnel-free relay

Two ways a remote agent can reach your Mac. **You want the first one today.**

| | **`ssh -R` tunnel** (this guide) | **Relay uplink** (design §5) |
|---|---|---|
| Status | **Works today**, no extra code | Designed, **not deployed** (phase 6) |
| Needs an SSH session open? | **Yes** — tunnel lives with the session | No |
| Off-LAN / Mac asleep / approve from phone while away? | No | Yes |
| Infra required | None (stock OpenSSH) | Cloudflare relay + pairing + APNs |
| How the remote reaches the Mac | you forward the Mac's local socket to it | the remote dials the relay outbound on `:443` |

So the tunnel isn't the destination — it's the shortcut that works *before* the
relay exists. The rest of this guide is the tunnel path.

---

## How it works

Reviewer 2's Mac listener binds a Unix socket
(`~/.control-tower/mac-hooks.sock`). SSH can forward a Unix socket from a remote
host straight to that socket. So the remote's Claude hooks talk to *your Mac's*
listener as if they were local:

```
remote host                                  your Mac
-----------                                  --------
[claude] ──fires hook──▶ control-tower-hook
                          │  connects to $CONTROL_TOWER_MAC_SOCKET
                          ▼
              /tmp/ct-host.sock  ═══ssh -R tunnel ═══▶  ~/.control-tower/mac-hooks.sock
                                                              │
                                                         [Reviewer 2.app]
                                                          ├ session appears in the island
                                                          └ PermissionRequest → you tap Allow/Deny
                          ◀──────────── directive ─────────────┘
[claude] continues or aborts
```

Nothing about the Mac side changes — a forwarded hook is indistinguishable from a
local one (it just carries the remote's hostname in its session id). The hook
**fails open within ~200 ms**: if the tunnel or your Mac is gone, Claude proceeds
with its own default. Monitoring never blocks your work.

---

## Prerequisites — get Reviewer 2 running on your Mac

The tunnel forwards to a socket the Mac app owns, so the app has to be running
first. Pick one:

```bash
# The notch app (recommended): builds + installs Reviewer 2.app, then launch it.
zsh scripts/build-island-app.sh
open -a "Reviewer 2"

# …or the headless monitor (no GUI), for a terminal-only setup:
zsh scripts/install-mac.sh
~/.control-tower/bin/control-tower-mac
```

> **✅ Check — the Mac is listening.**
> ```bash
> ls -l ~/.control-tower/mac-hooks.sock
> ```
> You should see the socket file (`srwx...`). No file → the app isn't running;
> start it before going on.

You'll also need:

- **OpenSSH ≥ 6.7** on both ends (Unix-domain `RemoteForward`, shipped since 2014).
- **The remote runs Claude Code** and has `python3` (3.6+ is fine) **or** is a Mac.

Throughout, replace `<remote-host>` with your SSH host (or a `~/.ssh/config`
alias) and `<you>` with your macOS short username (`id -un`).

---

## Step 1 — forward the socket (on your Mac)

Add a host block to **your Mac's** `~/.ssh/config`. `RemoteForward <remote-path>
<local-path>` creates `<remote-path>` *on the remote*, tunneled back to
`<local-path>` on your Mac. The `ControlMaster` lines keep one authenticated
connection warm and reuse it, so the tunnel survives closing the window and you
don't re-auth (or re-do Duo) for every command.

First give the multiplexing socket a home: `mkdir -p ~/.ssh/cm`. Then:

```sshconfig
Host <remote-host>
    HostName <remote-host>.example.com
    User <your-remote-user>

    # Keep one connection warm and reuse it (tunnel survives window close).
    ControlMaster auto
    ControlPersist 24h
    ControlPath ~/.ssh/cm/%C

    # Create /tmp/ct-host.sock on the remote → your Mac's listener socket.
    # The local (right-hand) path MUST be absolute — ~ is not expanded here.
    RemoteForward /tmp/ct-host.sock /Users/<you>/.control-tower/mac-hooks.sock
    StreamLocalBindUnlink yes
```

Notes:

- Replace `/Users/<you>` with your real `$HOME` (run `echo $HOME`).
- **No `ExitOnForwardFailure`** on purpose: if the remote `sshd` refuses socket
  forwarding, your normal login still works — you just see a "forwarding failed"
  warning instead of a broken shell.
- `StreamLocalBindUnlink yes` clears a stale socket left by an uncleanly-closed
  session (see [Troubleshooting](#troubleshooting) if you can't set it).

> **✅ Check — the forward lands on the remote.** Open the connection once
> (`ssh <remote-host>`) and, from another Mac terminal:
> ```bash
> ssh -O check <remote-host>                       # → "Master running (pid=…)"
> ssh <remote-host> 'ls -l /tmp/ct-host.sock'      # → the forwarded socket exists
> ```
> A socket on both ends means the cable is wired. If `ls` finds nothing, jump to
> Step 3 — the most common cause is connecting through an IDE, not a terminal.

## Step 2 — install the hook (on the remote)

The remote needs a tiny program that pings the forwarded socket on every Claude
event. **From your Mac, in this repo**, copy it over with three short,
quote-free commands (so nothing breaks on paste):

**Linux remote** (HPC login node, cloud VM — uses the dependency-free shim, runs
on Python 3.6+):

```sh
ssh <remote-host> mkdir -p .control-tower/bin
scp remote-bridge/standalone/control-tower-hook <remote-host>:.control-tower/bin/control-tower-hook
ssh <remote-host> chmod +x .control-tower/bin/control-tower-hook
```

**Mac remote** (a second Mac): run `zsh scripts/install-mac.sh` *on that Mac*
instead — it builds the native `control-tower-hook` to the same
`~/.control-tower/bin/` path. Everything below is then identical.

Now tell the remote's Claude Code to call it. Merge this into the remote's
`~/.claude/settings.json`. The inline `CONTROL_TOWER_MAC_SOCKET` env var points
the hook at the socket forwarded in Step 1; hook commands run through a shell, so
an inline var works:

```json
{
  "hooks": {
    "SessionStart":      [{ "matcher": "*", "hooks": [{ "type": "command", "command": "CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock ~/.control-tower/bin/control-tower-hook" }] }],
    "PreToolUse":        [{ "matcher": "*", "hooks": [{ "type": "command", "command": "CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock ~/.control-tower/bin/control-tower-hook" }] }],
    "PermissionRequest": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock ~/.control-tower/bin/control-tower-hook", "timeout": 86400 }] }],
    "Stop":              [{ "matcher": "*", "hooks": [{ "type": "command", "command": "CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock ~/.control-tower/bin/control-tower-hook" }] }],
    "SessionEnd":        [{ "matcher": "*", "hooks": [{ "type": "command", "command": "CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock ~/.control-tower/bin/control-tower-hook" }] }]
  }
}
```

`PermissionRequest` carries a long `timeout` so the hook can wait while you
decide; the others are fire-and-forget.

> **✅ Check — the hook is installed and fails open.** On the remote:
> ```bash
> echo '{}' | ~/.control-tower/bin/control-tower-hook; echo "exit=$?"
> ```
> With no Mac reachable yet this prints `exit=0` and nothing else — that's
> fail-open working. A "permission denied" or "not found" means the copy or
> `chmod` didn't take.

## Step 3 — plug in the cable, and use it

In a **real terminal** (Terminal.app, iTerm — *not* an IDE's integrated SSH),
open one connection and leave it:

```sh
ssh <remote-host>
```

That session carries the `RemoteForward`. Thanks to `ControlPersist 24h` the
tunnel stays alive ~24h even after you close the window; re-run `ssh
<remote-host>` to refresh after a long idle or a network drop.

> **⚠️ The #1 gotcha — IDE Remote-SSH won't carry the tunnel.** VS Code / Cursor
> Remote-SSH dial their *own* SSH connection (separate multiplexing), so the
> `RemoteForward` in your `~/.ssh/config` never runs there and no socket appears.
> Keep one plain terminal `ssh <remote-host>` open as "the cable" and do your
> actual work in the IDE — both reach the same `/tmp/ct-host.sock`, because it's a
> fixed path any remote process can use. The cable and the Claude session do **not**
> have to be the same connection.

Now run `claude` on the remote however you like — its sessions appear in your
Mac's island, badged **SSH**.

> **✅ Check — end to end.** With the cable open, from your Mac (it reuses the warm
> connection):
> ```sh
> echo '{"hook_event_name":"SessionStart","session_id":"smoke","source":"manual"}' \
>   | ssh <remote-host> CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock '~/.control-tower/bin/control-tower-hook'
> ```
> A `smoke` session should pop into the island. Then prove the round-trip:
> ```sh
> echo '{"hook_event_name":"PermissionRequest","session_id":"smoke","tool_name":"Bash","tool_input":{"command":"rm -rf build/"}}' \
>   | ssh <remote-host> CONTROL_TOWER_MAC_SOCKET=/tmp/ct-host.sock '~/.control-tower/bin/control-tower-hook'
> ```
> The island opens with **Allow / Deny**; your tap prints Claude's directive back
> on the Mac terminal and the command returns. ✅ You're done.

---

## Approve / deny

The app's default policy is **Ask**: a `PermissionRequest` from the remote pops a
card on the Mac, and your tap travels back down the same tunnel to the
still-blocked hook, which renders the directive in Claude's expected shape. If you
ignore it, it fails open after the Mac's decision timeout
(`CONTROL_TOWER_APPROVAL_TIMEOUT`, default 60 s) and Claude falls back to its own
dialog. Switch the island to **Monitor only** (menu-bar icon) if you want it to
observe without ever gating.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Session never appears | Is Reviewer 2 running? `ls ~/.control-tower/mac-hooks.sock`. Is a **plain-terminal** SSH session up with the forward? `ssh <remote-host> 'ls -l /tmp/ct-host.sock'`. If you only connect via VS Code/Cursor, see the cable gotcha in [Step 3](#step-3--plug-in-the-cable-and-use-it). |
| `remote port forwarding failed for listen path` | Stale socket on the remote from an uncleanly-closed session. With `StreamLocalBindUnlink yes` set (Step 1) sshd clears it automatically. No root on the remote `sshd`? Remove it yourself: `ssh <remote-host> 'rm -f /tmp/ct-host.sock'`, or give each host a unique path. |
| `ssh -O check` says "no such file" / no master | `ControlMaster` block missing, or `~/.ssh/cm` doesn't exist — `mkdir -p ~/.ssh/cm` and reconnect once. |
| Hook does nothing, Claude proceeds | That's fail-open working — the Mac/tunnel was unreachable. Check the socket path matches on both ends (`/tmp/ct-host.sock`). |
| Prompt never resolves | Island in Monitor-only mode (it defers), or the 60 s decision timeout elapsed. |
| `bash: -c: line 0: syntax error near unexpected token newline` | A multi-line paste got line-wrapped. Use the three short commands in Step 2 — never a single `cat >…` heredoc one-liner. |

## Security notes

- The tunnel rides your existing SSH auth — there's no extra account or key to
  manage, and traffic never leaves the SSH channel.
- Trust model for this path is "anyone who can write to the forwarded socket on
  the remote is you" (the same assumption SSH already makes about your shell).
  Per-remote keys + end-to-end encryption are the relay path's job
  ([`../design/ssh-bridge.md`](../design/ssh-bridge.md) §5.4), not this one.
- Nothing here touches `/etc` except the optional `StreamLocalBindUnlink` line,
  and nothing runs as root.

## How the shim works (for the curious)

The remote hook reads the Claude event on stdin, builds the v1 NDJSON envelope,
and connects to `$CONTROL_TOWER_MAC_SOCKET` (falling back to
`$CONTROL_TOWER_EDGE_SOCKET`, then `/tmp/ct-host.sock`). The load-bearing detail
is the session id: the Mac's `SessionIdentity` decoder only accepts the
`<host>:claude_code:<agent-local-id>` composite, so the shim constructs it from
the bare id Claude delivers (protocol.md §5.6) — a bare id is silently dropped by
the listener. The `controlbridge` Python package targets 3.9+; the
`remote-bridge/standalone/control-tower-hook` script is intentionally
dependency-free and 3.6-safe so it runs on older login nodes where the package
can't.
