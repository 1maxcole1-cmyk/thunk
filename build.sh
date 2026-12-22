#!/bin/bash
# Builds Thunk.app, installs it to Applications, and drops Thunk.zip into site/
# so the website can offer it for download.
#
#   ./build.sh
#
# Optional, if you ever pay for an Apple Developer account (removes the "can't verify" warning):
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Thunk"
BUNDLE_ID="app.thunk.mac"
VERSION="1.2.0"
MIN_MACOS="13.0"
SIGN_ID="${SIGN_ID:--}"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"
ZIP="$BUILD_DIR/$APP_NAME.zip"

step() { printf '\n\033[1m%s\033[0m\n' "$*"; }
good() { printf '\033[32m%s\033[0m\n' "$*"; }
bad()  { printf '\033[31m%s\033[0m\n' "$*"; }

if ! xcrun --find swiftc >/dev/null 2>&1; then
  bad "Swift isn't installed on this Mac yet."
  echo "Run this, let the installer finish, then run ./build.sh again:"
  echo
  echo "    xcode-select --install"
  exit 1
fi

step "1/4  Compiling"
rm -rf "$BUILD_DIR"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
if ! xcrun swiftc -O -swift-version 5 -suppress-warnings \
      -parse-as-library -target "arm64-apple-macos$MIN_MACOS" -sdk "$SDK" \
      -o "$APP/Contents/MacOS/$APP_NAME" app/Sources/*.swift 2> "$BUILD_DIR/errors.txt"; then
  cat "$BUILD_DIR/errors.txt"
  { echo "Thunk build failed. swiftc $(xcrun swiftc --version 2>&1 | head -1)"; cat "$BUILD_DIR/errors.txt"; } | pbcopy
  echo
  bad "The build failed. The errors are on your clipboard, so just paste them to Claude."
  exit 1
fi
good "Compiled."

step "2/4  Packaging"
sed -e "s/__NAME__/$APP_NAME/g" \
    -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" \
    -e "s/__VERSION__/$VERSION/g" \
    -e "s/__BUILD__/$BUILD_NUMBER/g" \
    -e "s/__MIN_MACOS__/$MIN_MACOS/g" \
    app/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
cp app/Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

step "3/4  Signing"
if [ "$SIGN_ID" = "-" ]; then
  # Ad-hoc: free, works fine, but friends see a one-time "can't verify" warning.
  codesign --force --sign - "$APP"
else
  codesign --force --options runtime --timestamp \
    --entitlements app/Thunk.entitlements --sign "$SIGN_ID" "$APP"
fi
codesign --verify --strict "$APP"
good "Signed."

step "4/4  Zipping for the website"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
cp "$ZIP" "site/$APP_NAME.zip"
SIZE_KB=$(( $(stat -f%z "$ZIP") / 1024 ))
cat > site/release.json <<EOF
{ "version": "$VERSION", "build": "$BUILD_NUMBER", "sizeKB": $SIZE_KB, "date": "$(date +%Y-%m-%d)" }
EOF
good "site/$APP_NAME.zip is ready ($SIZE_KB KB)."

step "Installing on this Mac"
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.5
DEST="/Applications"
if [ ! -w "$DEST" ]; then
  DEST="$HOME/Applications"
  mkdir -p "$DEST"
fi
REPLACED=0
[ -d "$DEST/$APP_NAME.app" ] && REPLACED=1
rm -rf "$DEST/$APP_NAME.app"
ditto "$APP" "$DEST/$APP_NAME.app"
if [ "${NO_OPEN:-0}" != "1" ]; then
  open "$DEST/$APP_NAME.app"
fi

echo
good "Done. Thunk is installed in $DEST."
if [ "$REPLACED" = 1 ] && [ "$SIGN_ID" = "-" ]; then
  # Each free (ad-hoc) build has a new signature, so macOS stops honoring the permissions
  # the old build had, even though the switches still look on.
  echo "Because this replaced an older build, go to System Settings > Privacy & Security >"
  echo "Accessibility and switch Thunk off and back on. If knocks still can't press keys,"
  echo "remove Thunk from that list with the minus button and add it back."
fi
echo "When you're happy with it, run ./deploy.sh to put the download page online."
