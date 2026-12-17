#!/bin/bash
# Puts the SwiftPM build into a Convertor.app bundle (ad-hoc signed). Called by scripts/mac.sh:
#   scripts/make-app.sh <swift build bin folder> <path of the .app to create>
set -euo pipefail
cd "$(dirname "$0")/.."

bin="$1"
app="$2"
work="$(dirname "$app")"
ffmpeg_root="${CONVERTOR_FFMPEG_ROOT:-$HOME/Library/Developer/Convertor/ffmpeg}"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Convertor" "$app/Contents/MacOS/Convertor"
# Resources (About artwork, fonts, logo) go into Contents/Resources/<target>, where the app looks
# first. Nothing may sit next to Contents, or code signing fails.
for b in "$bin"/Convertor_*.bundle; do
  [ -e "$b" ] || continue
  target="$(basename "$b" .bundle)"; target="${target#Convertor_}"
  src="$b"; [ -d "$b/Contents/Resources" ] && src="$b/Contents/Resources"
  mkdir -p "$app/Contents/Resources/$target"
  (cd "$src" && find . -mindepth 1 -maxdepth 1 ! -name Info.plist ! -name Contents -exec cp -R {} "$app/Contents/Resources/$target/" \;)
done
cp Support/Info.plist "$app/Contents/Info.plist"

# The icon (drawn by Icon/make-icon.py, in the style of Vector and Inspector): an .icns for every
# macOS, plus the current style (system shape and light) from Icon/AppIcon.icon where Xcode can.
iconset="$work/AppIcon.iconset"
rm -rf "$iconset"; mkdir -p "$iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s Support/AppIcon.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) Support/AppIcon.png --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
if xcrun actool Icon/AppIcon.icon --compile "$app/Contents/Resources" --platform macosx \
     --minimum-deployment-target 26.0 --app-icon AppIcon \
     --output-partial-info-plist "$work/icon-info.plist" >/dev/null 2>&1 \
   && [ -f "$app/Contents/Resources/Assets.car" ]; then
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$app/Contents/Info.plist"
fi

# FFmpeg (for MKV and friends), built once with scripts/mac.sh ffmpeg.
if [[ -x "$ffmpeg_root/bin/ffmpeg" && -x "$ffmpeg_root/bin/ffprobe" ]]; then
  cp "$ffmpeg_root/bin/ffmpeg" "$ffmpeg_root/bin/ffprobe" "$app/Contents/MacOS/"
  codesign --force --sign - "$app/Contents/MacOS/ffmpeg" "$app/Contents/MacOS/ffprobe"
else
  echo "Note: no FFmpeg bundled (run scripts/mac.sh ffmpeg to read MKV files)"
fi
codesign --force --sign - "$app"
echo "App: $app"
