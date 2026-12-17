#!/bin/bash
# Builds a small FFmpeg (ffmpeg + ffprobe) for Convertor into ~/Library/Developer/Convertor/ffmpeg/bin
# (outside the repo and iCloud). Run it via scripts/mac.sh ffmpeg.
# Downloads only the FFmpeg source (~11 MB). No Homebrew, no external libraries, LGPL only.
# Convertor uses it just to unpack MKV/AVI/TS files and add subtitles; video is still decoded and
# encoded on the Media Engine. The Xcode project copies the two tools into Convertor.app.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${FFMPEG_VERSION:-7.1.1}"
ROOT="${CONVERTOR_FFMPEG_ROOT:-$HOME/Library/Developer/Convertor/ffmpeg}"
SRC="$ROOT/src/ffmpeg-$VERSION"
mkdir -p "$ROOT/src"

if [[ ! -d "$SRC" ]]; then
  echo "Downloading FFmpeg $VERSION source…"
  curl -fL --progress-bar "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz" -o "$ROOT/src/ffmpeg.tar.xz"
  tar -xf "$ROOT/src/ffmpeg.tar.xz" -C "$ROOT/src"
  rm "$ROOT/src/ffmpeg.tar.xz"
fi

cd "$SRC"
# All built-in demuxers, decoders, parsers and filters (to read anything), but only the encoders
# and muxers Convertor needs. Nothing auto-detected, so the binaries depend only on macOS.
./configure \
  --prefix="$ROOT" \
  --disable-autodetect --disable-network --disable-doc --disable-ffplay --disable-debug \
  --disable-shared --enable-static \
  --disable-devices --disable-hwaccels \
  --disable-encoders --enable-encoder=aac,alac,movtext,subrip,pcm_s16le,pcm_s24le \
  --disable-muxers --enable-muxer=mov,mp4,srt \
  --extra-cflags="-mmacosx-version-min=14.0" --extra-ldflags="-mmacosx-version-min=14.0"
make -j"$(sysctl -n hw.ncpu)"
make install

"$ROOT/bin/ffmpeg" -hide_banner -version | head -1
echo "Built $ROOT/bin/ffmpeg and ffprobe. Now run scripts/mac.sh build."
