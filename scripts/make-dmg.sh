#!/bin/zsh
# Release disk image: dist/AICleaner.dmg (the name the download link uses), a copy with the
# version in its name, and SHA256SUMS.txt. Usage: scripts/build-app.sh && scripts/make-dmg.sh
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(cat VERSION)
APP=build/AICleaner.app
[[ -d "$APP" ]] || { echo "! build the app first: scripts/build-app.sh"; exit 1; }
codesign --verify --deep --strict "$APP"
# a release must not carry this machine's paths
if LC_ALL=C strings -a "$APP/Contents/MacOS/AICleaner" "$APP/Contents/Resources/aiclean" | grep -q -F "$HOME"; then
  echo "! the binaries carry $HOME"; exit 1
fi
STAGE=build/dmg
rm -rf "$STAGE" dist && mkdir -p "$STAGE" dist
ditto "$APP" "$STAGE/AICleaner.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "AICleaner $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov -quiet dist/AICleaner.dmg
hdiutil verify -quiet dist/AICleaner.dmg
cp dist/AICleaner.dmg "dist/AICleaner-$VERSION.dmg"
(cd dist && shasum -a 256 AICleaner.dmg "AICleaner-$VERSION.dmg" > SHA256SUMS.txt)
ls -la dist
