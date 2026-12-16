#!/bin/bash
# Builds Video.app into build/ (ad-hoc signed, for use on your own Macs).
# Usage: scripts/make-app.sh [--install]   (--install copies it to /Applications)
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product Video
bin="$(swift build -c release --show-bin-path)"

app="build/Video.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin/Video" "$app/Contents/MacOS/Video"
cp Support/Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Video.app
  cp -R "$app" /Applications/
  echo "Installed /Applications/Video.app"
fi
