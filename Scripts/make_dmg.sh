#!/usr/bin/env bash
# Build Talkty.app and package it into a drag-to-Applications DMG for release.
# Usage: Scripts/make_dmg.sh [debug|release] [--no-build]   (default: release)
#   --no-build  package the existing dist/Talkty.app as-is (e.g. after a CI re-sign)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="release"
NO_BUILD=0
for a in "$@"; do
    case "$a" in
        debug|release) CONFIG="$a" ;;
        --no-build) NO_BUILD=1 ;;
        *) echo "unknown arg: $a" >&2; exit 2 ;;
    esac
done
. Scripts/build_version.sh
APP="dist/Talkty.app"

# Build + sign the app first (no --install — that's for local installs).
[ "$NO_BUILD" = "1" ] || TALKTY_VERSION="$VERSION" Scripts/make_app.sh "$CONFIG"

# Match the signed bundle even when packaging an existing build.
VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
DMG="dist/Talkty-$VERSION.dmg"

echo "==> Staging DMG contents…"
STAGE="$(mktemp -d)/Talkty"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Talkty.app"          # ditto preserves the code signature
ln -s /Applications "$STAGE/Applications"  # drag-to-install target

echo "==> Building ${DMG}…"
rm -f "$DMG"
hdiutil create -volname "Talkty" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"

SIZE="$(/usr/bin/du -h "$DMG" | cut -f1 | tr -d ' ')"
echo "==> Done: $DMG ($SIZE)"
