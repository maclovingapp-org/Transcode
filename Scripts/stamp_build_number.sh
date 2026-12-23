#!/bin/bash
# Stamps a monotonic build number into the built Info.plist and back into Config/Version.xcconfig.
# Build number = number of commits on HEAD (git), or a local counter when not in a git repository.
# Idempotent: rewriting the same number leaves the xcconfig untouched.
set -euo pipefail

ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
XCCONFIG="$ROOT/Config/Version.xcconfig"
COUNTER="$ROOT/.local-build-counter"

if [ -n "${TRANSCODE_BUILD_NUMBER:-}" ]; then
  BUILD="$TRANSCODE_BUILD_NUMBER"   # set by build_release.sh for the upcoming release commit
elif git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  BUILD=$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)
else
  PREV=$(cat "$COUNTER" 2>/dev/null || echo 0)
  BUILD=$((PREV + 1))
  echo "$BUILD" > "$COUNTER"
fi

CURRENT=$(sed -n 's/^CURRENT_PROJECT_VERSION = //p' "$XCCONFIG")
# Macloving releases pass CURRENT_PROJECT_VERSION on the xcodebuild command line (the build number comes
# from macloving.app). When it differs from the xcconfig, keep it and touch nothing.
if [ -n "${CURRENT_PROJECT_VERSION:-}" ] && [ "$CURRENT_PROJECT_VERSION" != "$CURRENT" ]; then
  echo "Build number: $CURRENT_PROJECT_VERSION (set by the build)"
  exit 0
fi
if [ "$CURRENT" != "$BUILD" ]; then
  sed -i '' "s/^CURRENT_PROJECT_VERSION = .*/CURRENT_PROJECT_VERSION = $BUILD/" "$XCCONFIG"
fi

if [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${INFOPLIST_PATH:-}" ]; then
  PLIST="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
  if [ -f "$PLIST" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$PLIST"
  fi
  mkdir -p "$DERIVED_FILE_DIR"
  echo "$BUILD" > "$DERIVED_FILE_DIR/build-number.stamp"
fi
echo "Build number: $BUILD"
