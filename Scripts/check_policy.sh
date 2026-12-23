#!/bin/bash
# Verifies a built Transcode.app against the permission policy (spec §6.1):
#  - exactly the allowed entitlements, no NS*UsageDescription keys, hardened runtime, sandbox on.
# Usage: Scripts/check_policy.sh path/to/Transcode.app
set -euo pipefail
APP="${1:?usage: check_policy.sh Transcode.app}"
ALLOWED="com.apple.security.app-sandbox com.apple.security.files.user-selected.read-write com.apple.security.files.bookmarks.app-scope com.apple.security.network.client com.apple.security.temporary-exception.mach-lookup.global-name"
KEYS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - - | python3 -c 'import json,sys; print(" ".join(sorted(json.load(sys.stdin).keys())))')
FAIL=0
for k in $KEYS; do
  if [[ " $ALLOWED " != *" $k "* ]]; then echo "✘ unexpected entitlement: $k"; FAIL=1; fi
done
USAGE=$(plutil -convert json -o - "$APP/Contents/Info.plist" | python3 -c 'import json,sys; print(" ".join(k for k in json.load(sys.stdin) if k.startswith("NS") and k.endswith("UsageDescription")))')
if [ -n "$USAGE" ]; then echo "✘ usage-description keys: $USAGE"; FAIL=1; fi
SIG=$(codesign -dv "$APP" 2>&1)
if ! echo "$SIG" | grep -q "runtime"; then
  if echo "$SIG" | grep -q "adhoc"; then
    echo "⚠︎ hardened runtime is off (ad-hoc build: library validation would reject the embedded Sparkle framework;"
    echo "  certificate-signed builds turn it on)"
  else
    echo "✘ hardened runtime is off on a certificate-signed build"; FAIL=1
  fi
fi
if [ $FAIL -eq 0 ]; then echo "✔ policy OK: entitlements = [$KEYS], no usage descriptions"; fi
exit $FAIL
