#!/bin/bash
# Build Clickless.app. `scripts/build.sh install` also copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=build/Clickless.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Clickless "$APP/Contents/MacOS/Clickless"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# A stable signature keeps the Accessibility permission across rebuilds.
# Uses a local self-signed identity if one exists, otherwise ad-hoc.
KC="$HOME/Library/Application Support/Clickless/signing/clickless.keychain-db"
if [ -f "$KC" ]; then
  security unlock-keychain -p clickless "$KC"
  codesign --force --sign "Clickless Local Signing" --identifier io.github.cubres.clickless "$APP"
else
  codesign --force --sign - --identifier io.github.cubres.clickless "$APP"
fi
codesign -dr - "$APP" 2>&1 | tail -1

if [ "${1:-}" = "install" ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Clickless.app"
  cp -R "$APP" "$HOME/Applications/Clickless.app"
  echo "installed: $HOME/Applications/Clickless.app"
fi
