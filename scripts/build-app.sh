#!/bin/zsh
# Builds "build/OBSBOT Overlay.app" (release) and signs it.
# Signing identity, first match wins:
#   1. $SIGN_IDENTITY (name or SHA-1 from `security find-identity -p codesigning -v`)
#   2. the file .signing-identity in the project root (one line, not committed)
#   3. ad hoc ("-")
# A real identity keeps the camera permission across rebuilds; ad hoc asks again each time.
set -euo pipefail
cd "${0:A:h}/.."
IDENTITY="${SIGN_IDENTITY:-}"
[[ -z "$IDENTITY" && -f .signing-identity ]] && IDENTITY="$(head -1 .signing-identity)"
IDENTITY="${IDENTITY:--}"

swift build -c release --product ObsbotOverlay
swift build -c release --product obsbot
BIN="$(swift build -c release --show-bin-path)"

APP="build/OBSBOT Overlay.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ObsbotOverlay" "$APP/Contents/MacOS/ObsbotOverlay"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/obsbot" build/obsbot

# Hardened runtime needs the camera entitlement, or the preview is denied without a prompt.
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/ObsbotOverlay.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
echo "built: $PWD/$APP (signed: $IDENTITY)"
echo "cli:   $PWD/build/obsbot"
