# Video

A small, simple video converter for Apple Silicon: drop in a file, pick a preset, get HEVC out.
Encoding runs on the Media Engine; upscaling to 4K uses Apple's ML super resolution where possible.

## Status: step 1 prototype

`hevcconvert` is a command-line test bench for the conversion engine (`ConverterCore`).
The SwiftUI app comes in step 2 and reuses the same engine.

Requires macOS 26 and Xcode 26 (Swift 6.2).

```sh
swift build -c release
.build/release/hevcconvert ~/Movies/clip.mp4                      # 4K, ML super resolution
.build/release/hevcconvert ~/Movies/clip.mp4 --scaler lanczos     # 4K, classic GPU scaling
.build/release/hevcconvert ~/Movies/clip.mp4 --keep-size          # HEVC only, same size
scripts/compare.sh ~/Movies/clip.mp4 20                           # first 20 s with each scaler
```

## How it works

1. **Decode** with `AVAssetReader` (hardware decoder) into IOSurface-backed NV12 frames.
2. **Upscale** to fit 3840x2160, keeping the aspect ratio:
   - `ml`: VideoToolbox `VTFrameProcessor` + `VTSuperResolutionScalerConfiguration` (macOS 26).
     Temporal model: each frame also sees the previous source and result. Apple limits input to
     1920x1080 and fixed integer factors, so the result is resized to the exact target when needed.
     The model is downloaded by macOS on first use.
   - `lanczos`: Core Image Lanczos on the GPU. Used automatically when the source is larger than
     1080p or ML is unavailable.
3. **Encode** HEVC with `AVAssetWriter`, requiring the hardware encoder (constant quality, BT.709).
4. **Audio** is copied untouched (re-encoded to AAC only if the container can't hold it).

## Known limits of the prototype

- 8-bit SDR output only; HDR / 10-bit sources are converted to 8-bit.
- Non-square pixels (anamorphic DVD video) are not corrected yet.
- Subtitles and chapters are dropped.
