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
# Resources (About artwork, Space Age font) go into Contents/Resources/<target>, where the app
# looks first. Nothing may sit next to Contents, or code signing fails.
mkdir -p "$app/Contents/Resources"
for b in "$bin"/Convertor_*.bundle; do
  [ -e "$b" ] || continue
  target="$(basename "$b" .bundle)"; target="${target#Convertor_}"
  src="$b"; [ -d "$b/Contents/Resources" ] && src="$b/Contents/Resources"
  mkdir -p "$app/Contents/Resources/$target"
  (cd "$src" && find . -mindepth 1 -maxdepth 1 ! -name Info.plist ! -name Contents -exec cp -R {} "$OLDPWD/$app/Contents/Resources/$target/" \;)
done
cp Support/Info.plist "$app/Contents/Info.plist"
# FFmpeg (for MKV and friends), if built with scripts/build-ffmpeg.sh.
if [[ -x Vendor/ffmpeg/bin/ffmpeg && -x Vendor/ffmpeg/bin/ffprobe ]]; then
  cp Vendor/ffmpeg/bin/ffmpeg Vendor/ffmpeg/bin/ffprobe "$app/Contents/MacOS/"
  codesign --force --sign - "$app/Contents/MacOS/ffmpeg" "$app/Contents/MacOS/ffprobe"
  echo "Bundled FFmpeg"
else
  echo "Note: no FFmpeg bundled (run scripts/build-ffmpeg.sh to read MKV files)"
fi
codesign --force --sign - "$app"
echo "Built $app"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Convertor.app
  cp -R "$app" /Applications/
  echo "Installed /Applications/Convertor.app"
fi
