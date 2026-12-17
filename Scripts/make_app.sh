#!/usr/bin/env bash
# Assemble Talkty.app from the SwiftPM build, sign it, and optionally install it.
# Usage: Scripts/make_app.sh [debug|release] [--install]   (default: release)
#   --install  also replace /Applications/Talkty.app with the fresh build
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="release"
INSTALL=0
for a in "$@"; do
    case "$a" in
        debug|release) CONFIG="$a" ;;
        --install) INSTALL=1 ;;
        *) echo "unknown arg: $a" >&2; exit 2 ;;
    esac
done
. Scripts/build_version.sh
APP="dist/Talkty.app"
BUNDLE_ID="hr.version2.talkty"

# The macOS 27 SDK's SwiftUI is backed by the SwiftUIMacros compiler plugin, which
# Command Line Tools don't ship (Xcode does) — `@State` fails to compile against it.
# Without the plugin, build against the newest 26.x SDK the CLT still carries.
# An explicit SDKROOT always wins.
DEV="$(xcode-select -p)"
if [ -z "${SDKROOT:-}" ] && ! ls "$DEV"/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib >/dev/null 2>&1; then
    FALLBACK_SDK="$(ls -d "$DEV"/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1 || true)"
    if [ -n "$FALLBACK_SDK" ]; then
        export SDKROOT="$FALLBACK_SDK"
        echo "==> No SwiftUIMacros plugin in this toolchain — building against $(basename "$SDKROOT")"
    fi
fi

echo "==> Building ($CONFIG)…"
swift build -c "$CONFIG" --product Talkty >/dev/null

echo "==> Assembling $APP (v$VERSION)…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/Talkty" "$APP/Contents/MacOS/Talkty"
# Keep the symbols in the build tree for debugging, out of the signed app.
if [ "$CONFIG" = "release" ]; then
    /usr/bin/strip -S -x "$APP/Contents/MacOS/Talkty"
fi
[ -f Resources/Talkty.icns ] && cp Resources/Talkty.icns "$APP/Contents/Resources/Talkty.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Talkty</string>
    <key>CFBundleDisplayName</key><string>Talkty</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>Talkty</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleIconFile</key><string>Talkty</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Talkty records speech for dictation. Local models process it on this Mac. Choosing a cloud model sends audio to OpenRouter.</string>
</dict>
</plist>
PLIST

# Only local installs may reuse an installed Apple Development identity.
# Never select a personal development certificate for a distribution build.
DEST="/Applications/Talkty.app"
INSTALLED_DEV=""
REQUIREMENT=""
if [ "$INSTALL" = "1" ] && [ -d "$DEST" ]; then
    REQUIREMENT="$(codesign -d -r- "$DEST" 2>/dev/null | sed -n 's/^designated => //p')"
    INSTALLED_DEV="$(codesign -dvv "$DEST" 2>&1 | sed -n 's/^Authority=\(Apple Development: .*\)$/\1/p')"
fi

TALKTY_KC="$HOME/Library/Keychains/talkty-dev.keychain-db"
if [ -n "${TALKTY_SIGN_ID:-}" ]; then
    SIGN_ID="$TALKTY_SIGN_ID"
elif [ -n "$INSTALLED_DEV" ]; then
    codesign --verify --strict "$DEST"
    SIGN_ID="$INSTALLED_DEV"
elif [ -f "$TALKTY_KC" ] && security find-identity -p codesigning -v "$TALKTY_KC" 2>/dev/null | grep -q "Talkty Dev"; then
    SIGN_ID="Talkty Dev"
    security unlock-keychain -p talkty-dev "$TALKTY_KC" 2>/dev/null || true
    # codesign resolves the identity via the keychain search list — ensure ours is in it.
    if ! security list-keychains -d user | grep -q "talkty-dev.keychain"; then
        security list-keychains -d user -s "$TALKTY_KC" $(security list-keychains -d user | xargs -n1)
    fi
else
    SIGN_ID="-"
fi

echo "==> Code-signing ($([ "$SIGN_ID" = "-" ] && echo ad-hoc || echo certificate))…"
codesign --force --deep --sign "$SIGN_ID" "$APP"
codesign --verify --strict --verbose=1 "$APP"

if [ "$INSTALL" = "1" ]; then
    # A working app can lose Accessibility and Microphone access on a signer
    # change. Ad hoc installs have no stable requirement to preserve.
    if [ -n "$REQUIREMENT" ] && ! codesign --verify -R="$REQUIREMENT" "$APP" 2>/dev/null; then
        echo "Signing identity change may reset Accessibility and Microphone permissions." >&2
        if [ -z "${TALKTY_SIGN_ID:-}" ] || [ "$SIGN_ID" = "-" ]; then
            echo "Keeping the installed app. Set TALKTY_SIGN_ID to a certificate to switch deliberately." >&2
            exit 1
        fi
    fi
    echo "==> Installing to ${DEST}…"
    if pgrep -f "^$DEST/Contents/MacOS/Talkty( |$)" >/dev/null; then
        echo "Finish recording and quit Talkty before installing." >&2
        exit 1
    fi
    # Stage on the destination volume. Keep the existing app in place until the
    # replacement verifies. A successful install leaves no duplicate .app in dist.
    STAGING="$(mktemp -d /Applications/.talkty-install.XXXXXXXX)"
    trap 'rm -rf "$STAGING"' EXIT
    ditto "$APP" "$STAGING/Talkty.app"
    codesign --verify --strict --deep "$STAGING/Talkty.app"
    if [ -e "$DEST" ]; then
        test "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")" = "$BUNDLE_ID"
        /usr/bin/swift - "$STAGING/Talkty.app" "$DEST" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
if renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) != 0 {
    perror("Cannot replace Talkty atomically")
    exit(1)
}
SWIFT
    else
        mv "$STAGING/Talkty.app" "$DEST"
    fi
    codesign --verify --strict --deep "$DEST"
    mv "$APP" "$STAGING/build.app"
    APP="$DEST"
    echo "    installed (signature preserved)."
fi

echo "==> Done: $APP"
