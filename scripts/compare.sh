#!/bin/bash
# Converts the first N seconds of a clip with each upscaler and prints speed and size,
# so the results can be compared side by side in QuickTime.
# Usage: scripts/compare.sh <video> [seconds]
set -euo pipefail

input="$1"
seconds="${2:-20}"
cd "$(dirname "$0")/.."
swift build -c release
bin="$(swift build -c release --show-bin-path)/hevcconvert"

dir="$(dirname "$input")"
name="$(basename "${input%.*}")"
for scaler in ml lanczos; do
  out="$dir/$name-compare-$scaler.mov"
  rm -f "$out"
  "$bin" "$input" --scaler "$scaler" --seconds "$seconds" -o "$out"
done
