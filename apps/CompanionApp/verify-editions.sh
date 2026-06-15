#!/usr/bin/env bash
# verify-editions.sh — regression guard for the free/paid Companion split.
#
# The whole free-edition gate hinges on one pbxproj fact: the free target
# (com.reviewer2.companion.free) must carry the R2_LAN_ONLY compile condition in
# EVERY build configuration, and the paid target (com.reviewer2.companion) must
# carry it in NONE. If that ever regresses, the free .app would silently compile
# the paid off-LAN/relay path back in (the audit's "single-flag dependency"
# risk). This script asserts the invariant straight from the project file with
# no Xcode/SDK needed, so it can run anywhere (CI included).
#
# Usage:  apps/CompanionApp/verify-editions.sh
# Exits non-zero (and explains) on any violation.

set -euo pipefail

PBXPROJ="$(cd "$(dirname "$0")" && pwd)/CompanionApp.xcodeproj/project.pbxproj"
FREE_ID="com.reviewer2.companion.free"
PAID_ID="com.reviewer2.companion"
FLAG="R2_LAN_ONLY"

[ -f "$PBXPROJ" ] || { echo "FAIL: pbxproj not found at $PBXPROJ"; exit 1; }

# Walk each XCBuildConfiguration block. For every app-target config (one that
# declares a PRODUCT_BUNDLE_IDENTIFIER), enforce: free ⇒ has flag, paid ⇒ no flag.
awk -v free="$FREE_ID" -v paid="$PAID_ID" -v flag="$FLAG" '
  /isa = XCBuildConfiguration;/ { inblock=1; bid=""; hasflag=0; next }
  inblock && /PRODUCT_BUNDLE_IDENTIFIER = / {
    line=$0; sub(/.*PRODUCT_BUNDLE_IDENTIFIER = /,"",line); sub(/;.*/,"",line); bid=line
  }
  inblock && index($0, flag) { hasflag=1 }
  inblock && /name = (Debug|Release);/ {
    cfg=$0; sub(/.*name = /,"",cfg); sub(/;.*/,"",cfg)
    if (bid == free) {
      if (!hasflag) { printf("FAIL: free target config (%s) is MISSING %s\n", cfg, flag); bad=1 }
      else { printf("ok: free  %-7s has %s\n", cfg, flag) }
    } else if (bid == paid) {
      if (hasflag) { printf("FAIL: paid target config (%s) UNEXPECTEDLY has %s\n", cfg, flag); bad=1 }
      else { printf("ok: paid  %-7s has no %s\n", cfg, flag) }
    }
    inblock=0
  }
  END {
    # Sanity: the flag must appear exactly twice total (free Debug + Release).
    if (bad) { exit 1 }
  }
' "$PBXPROJ"

# Belt-and-suspenders: the flag must appear exactly twice in the whole project
# (free Debug + free Release) — nowhere else.
count="$(grep -c "$FLAG" "$PBXPROJ" || true)"
if [ "$count" != "2" ]; then
  echo "FAIL: expected $FLAG exactly twice in pbxproj (free Debug+Release), found $count"
  exit 1
fi

echo "PASS: free/paid edition gate is intact ($FLAG present in both free configs, absent from paid)."
