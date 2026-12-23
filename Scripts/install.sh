#!/bin/bash
# Builds Transcode and installs it to /Applications, replacing the previous copy, then relaunches it.
#
#   Scripts/install.sh            # Release build (default)
#   Scripts/install.sh Debug      # Debug build
#
# The new app is copied next to the old one and swapped in with a single rename, so /Applications
# never holds a half-copied app. Signed with the project's Apple Development identity, so macOS keeps
# treating every build as the same app.
set -euo pipefail

CONFIG=${1:-Release}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DERIVED="$ROOT/build/DerivedData"
BUILT="$DERIVED/Build/Products/$CONFIG/Transcode.app"
DEST=/Applications/Transcode.app
STAGE=/Applications/.Transcode.app.installing
OLD=/Applications/.Transcode.app.previous
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

cd "$ROOT"
command -v xcodegen >/dev/null && xcodegen generate --quiet

echo "▸ Building ($CONFIG)"
LOG=$(mktemp -t transcode-install)
if ! xcodebuild -scheme Transcode -configuration "$CONFIG" -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath "$DERIVED" build >"$LOG" 2>&1; then
  grep -E "error:" "$LOG" | sort -u | head -20
  echo "Build failed — log: $LOG"; exit 1
fi
rm -f "$LOG"

codesign --verify --deep --strict "$BUILT"

echo "▸ Installing to $DEST"
rm -rf "$STAGE" "$OLD"
ditto "$BUILT" "$STAGE"

# Quit the running copy (wherever it was launched from) before swapping. SIGTERM is handled like ⌘Q,
# so if a conversion is running Transcode asks first; we wait for the answer rather than force-quit.
if pgrep -x Transcode >/dev/null; then
  pkill -TERM -x Transcode || true
  for _ in $(seq 1 600); do pgrep -x Transcode >/dev/null || break; sleep 0.1; done
  if pgrep -x Transcode >/dev/null; then
    rm -rf "$STAGE"
    echo "Transcode is still running (conversion in progress?) — not replacing it. Quit it and run again."; exit 1
  fi
fi

[ -d "$DEST" ] && mv "$DEST" "$OLD"
mv "$STAGE" "$DEST"
rm -rf "$OLD"

# Make /Applications the copy Launch Services opens, not the one in DerivedData.
"$LSREGISTER" -u "$BUILT" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$DEST"

VERSION=$(defaults read "$DEST/Contents/Info" CFBundleShortVersionString)
BUILD=$(defaults read "$DEST/Contents/Info" CFBundleVersion)
echo "▸ Installed Transcode $VERSION ($BUILD)"
codesign -dv "$DEST" 2>&1 | grep -E "^Authority=Apple|^TeamIdentifier" | head -2

open "$DEST"
