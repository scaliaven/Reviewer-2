#!/usr/bin/env sh
# Reviewer 2 remote edge-agent installer skeleton.
#
# Per docs/design/ssh-bridge.md §5.3:
#   - Per-user install under ~/.control-tower/edge/, no root, no sshd edits.
#   - Verifies tarball against a SHA-256 baked into THIS script.
#   - Idempotent — refuses to overwrite an existing install without consent.
#   - launchd plist (macOS) | systemd --user unit (Linux+systemd) | nohup fallback.
#
# PHASE-3: fill in INSTALL_BASE_URL, PLACEHOLDER_SHA256, and the signed-tarball
# fetch + verification flow. Phase 1 only ships the structure.

set -eu
# POSIX shells lack pipefail; we run linearly and check exit codes inline.

VERSION="0.1.0"
INSTALL_BASE_URL="https://install.control-tower.example"
TARBALL="edge-v${VERSION}.tar.gz"
PLACEHOLDER_SHA256="0000000000000000000000000000000000000000000000000000000000000000"

EDGE_HOME="${HOME}/.control-tower/edge"
VERSIONS_DIR="${EDGE_HOME}/versions"
TARGET_DIR="${VERSIONS_DIR}/${VERSION}"
CURRENT_LINK="${EDGE_HOME}/current"

log() { printf '[control-tower-edge] %s\n' "$*"; }
die() { printf '[control-tower-edge] ERROR: %s\n' "$*" >&2; exit 1; }

detect_platform() {
  case "$(uname -s)" in
    Darwin) echo "darwin" ;;
    Linux)
      if command -v systemctl >/dev/null 2>&1; then
        echo "linux-systemd"
      else
        echo "linux-nohup"
      fi
      ;;
    *) echo "unknown" ;;
  esac
}

confirm_overwrite() {
  if [ -L "$CURRENT_LINK" ] || [ -d "$TARGET_DIR" ]; then
    log "An existing install was detected at ${CURRENT_LINK}."
    printf 'Overwrite? [y/N] '
    read -r reply
    case "$reply" in
      y|Y|yes|YES) : ;;
      *) die "Aborted by user." ;;
    esac
  fi
}

fetch_and_verify() {
  # PHASE-3: download "${INSTALL_BASE_URL}/${TARBALL}" and the matching
  # detached signature, then verify against PLACEHOLDER_SHA256 and the
  # signing key shipped with this script. Until phase 3 we expect the
  # tarball to already be present beside the installer (for dev use).
  log "Phase-3 stub: skipping download/verify of ${TARBALL}."
  log "Expected SHA-256 (placeholder): ${PLACEHOLDER_SHA256}"
}

unpack() {
  mkdir -p "$TARGET_DIR"
  # PHASE-3: tar -xzf "$TARBALL" -C "$TARGET_DIR"
  log "Phase-3 stub: would unpack ${TARBALL} into ${TARGET_DIR}."
  ln -snf "$TARGET_DIR" "$CURRENT_LINK"
  log "Linked ${CURRENT_LINK} -> ${TARGET_DIR}"
}

write_launchd_plist() {
  PLIST_DIR="${HOME}/Library/LaunchAgents"
  PLIST_PATH="${PLIST_DIR}/com.control-tower.edge.plist"
  mkdir -p "$PLIST_DIR"
  cat >"$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.control-tower.edge</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/env</string>
    <string>python3</string>
    <string>-m</string>
    <string>controlbridge.daemon</string>
    <string>start</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
PLIST
  log "Wrote ${PLIST_PATH}"
  log "Activate with: launchctl load ${PLIST_PATH}"
}

write_systemd_unit() {
  UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  UNIT_PATH="${UNIT_DIR}/control-tower-edge.service"
  mkdir -p "$UNIT_DIR"
  cat >"$UNIT_PATH" <<UNIT
[Unit]
Description=Reviewer 2 edge agent
After=network-online.target

[Service]
ExecStart=/usr/bin/env python3 -m controlbridge.daemon start
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
  log "Wrote ${UNIT_PATH}"
  log "Activate with: systemctl --user daemon-reload && systemctl --user enable --now control-tower-edge.service"
}

write_nohup_runner() {
  RUNNER="${EDGE_HOME}/run.sh"
  cat >"$RUNNER" <<'RUN'
#!/usr/bin/env sh
exec /usr/bin/env python3 -m controlbridge.daemon start
RUN
  chmod 0700 "$RUNNER"
  log "Wrote ${RUNNER}"
  log "Activate with: nohup ${RUNNER} >/dev/null 2>&1 &"
}

main() {
  if [ "$(id -u)" = "0" ]; then
    die "Refusing to install as root — Reviewer 2 edge is a per-user agent."
  fi
  mkdir -p "$EDGE_HOME" "$VERSIONS_DIR"
  chmod 0700 "$HOME/.control-tower" "$EDGE_HOME" 2>/dev/null || true

  confirm_overwrite
  fetch_and_verify
  unpack

  platform="$(detect_platform)"
  case "$platform" in
    darwin)        write_launchd_plist ;;
    linux-systemd) write_systemd_unit ;;
    linux-nohup)   write_nohup_runner ;;
    *)             die "Unsupported platform: $(uname -s)" ;;
  esac

  log "Install scaffolded. Pair with: control-tower-edge pair <code>"
}

main "$@"
