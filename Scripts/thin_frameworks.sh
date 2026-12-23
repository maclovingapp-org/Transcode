#!/bin/bash
# Transcode is Apple silicon only, but Sparkle's Swift package ships a Universal framework. Strips every
# architecture except arm64 from the embedded frameworks (Sparkle, its Autoupdate, Updater.app and XPC
# services), then re-signs them inside-out with the build's identity, keeping their identifiers,
# entitlements and hardened runtime. Xcode signs the app afterwards; a Developer ID export re-signs it all.
set -euo pipefail

FRAMEWORKS="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
[ -d "$FRAMEWORKS" ] || exit 0

thinned=()
while IFS= read -r -d '' file; do
  archs=$(lipo -archs "$file" 2>/dev/null) || continue   # not Mach-O
  [ "$archs" = arm64 ] && continue
  [[ " $archs " == *" arm64 "* ]] || { echo "error: $file has no arm64 slice ($archs)" >&2; exit 1; }
  lipo "$file" -thin arm64 -output "$file.thin"
  mv "$file.thin" "$file"
  thinned+=("$file")
done < <(find "$FRAMEWORKS" -type f -perm +111 -print0)

[ ${#thinned[@]} -gt 0 ] || exit 0
echo "Thinned to arm64: ${thinned[*]#"$FRAMEWORKS/"}"

if [ "${CODE_SIGNING_ALLOWED:-YES}" != YES ] || [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  exit 0
fi
sign() { codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --preserve-metadata=identifier,entitlements,flags,runtime "$1"; }
# Deepest code first: XPC services, helpers, then each framework.
while IFS= read -r -d '' bundle; do sign "$bundle"; done \
  < <(find "$FRAMEWORKS" -depth \( -name '*.xpc' -o -name '*.app' \) -print0)
while IFS= read -r -d '' framework; do
  [ -f "$framework/Versions/B/Autoupdate" ] && sign "$framework/Versions/B/Autoupdate"
  sign "$framework"
done < <(find "$FRAMEWORKS" -maxdepth 1 -name '*.framework' -print0)
