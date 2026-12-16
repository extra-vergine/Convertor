#!/bin/bash
# Builds Convertor.app into build/ (ad-hoc signed, for use on your own Macs).
# Usage: scripts/make-app.sh [--install]   (--install copies it to /Applications)
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product Convertor
bin="$(swift build -c release --show-bin-path)"

app="build/Convertor.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin/Convertor" "$app/Contents/MacOS/Convertor"
cp Support/Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Convertor.app
  cp -R "$app" /Applications/
  echo "Installed /Applications/Convertor.app"
fi
