#!/usr/bin/env bash
# Install the control-tower Mac core: build the release binaries and drop them
# under ~/.control-tower/bin as `control-tower-mac` (the monitor) and
# `control-tower-hook` (the hook CLI Claude Code invokes).
#
# This does NOT edit any Claude settings — it prints the hook JSON to wire up
# yourself. Repo-scoped (./.claude/settings.json) is the safe default; global
# (~/.claude/settings.json) monitors every session but stacks onto any other
# notch apps' hooks.
#
# Usage: zsh scripts/install-mac.sh   (run from the repo root)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

DEST="${CONTROL_TOWER_BIN:-$HOME/.control-tower/bin}"

echo "==> Building release binaries (ControlMac, ControlHookMac)…"
swift build -c release --product ControlMac --product ControlHookMac

BIN="$(swift build -c release --show-bin-path)"

echo "==> Installing to $DEST"
mkdir -p "$DEST"
install -m 0755 "$BIN/ControlMac"     "$DEST/control-tower-mac"
install -m 0755 "$BIN/ControlHookMac" "$DEST/control-tower-hook"

HOOK="$DEST/control-tower-hook"
cat <<EOF

==> Installed:
  $DEST/control-tower-mac    (the monitor — run this in a terminal)
  $HOOK   (the hook CLI Claude invokes)

==> Run the monitor:
  $DEST/control-tower-mac
  # decision policy: CONTROL_TOWER_MAC_DECISION=allow|deny|defer (default defer)

==> Wire Claude Code's hooks to it (repo-scoped → ./.claude/settings.json,
    or global → ~/.claude/settings.json). Each of these events:
  SessionStart, PreToolUse, PermissionRequest (timeout 86400), Stop, SessionEnd
  should run: $HOOK

  Minimal hook entry:
  {
    "type": "command",
    "command": "$HOOK"
  }

The hook fails open within 200 ms if the monitor isn't running, so it is safe
to leave registered even when control-tower-mac is not up.
EOF
