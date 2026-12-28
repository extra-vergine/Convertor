# Convertor

A small, simple video converter for Apple Silicon: drop in a file, pick a preset, get HEVC out.
Encoding runs on the Media Engine; upscaling to 4K uses Apple's ML super resolution where possible.

## The app

```sh
scripts/mac.sh ffmpeg    # once: builds the bundled FFmpeg (MKV support)
scripts/mac.sh run       # builds Convertor.app and opens it
scripts/mac.sh install   # Release build, copied to /Applications
```

Or open `Convertor.xcodeproj` in Xcode (scheme Convertor, My Mac, ⌘R). How builds, tests and releases work is in
CLAUDE.md and docs/RELEASE.md.

Drop videos on the window (or click Choose…), pick a preset, and the result lands next to the
original, e.g. `Holiday (4K HEVC).mov`. Files run one after another.
Custom's **Save to** puts results in another folder and recreates the dropped folders there; a different film
with the same name gets a number (`Alien (4K HEVC) 2.mov`).

- **HEVC, 4K**: upscales to fit 3840×2160 (scaler hardware by default), encodes on the Media Engine.
- **HEVC, same size**: encodes on the Media Engine without resizing.

- **Custom**: every option, and your own presets saved under a name (`CustomPresets`, `NamedPresets`).

**Test clip**: Convert 30 Seconds in a file's preview converts a temporary clip with the chosen preset, compares it with
the original in the player and estimates the size of the whole result (`Converter.convertTestClip`, `TestClip`).

**Settings (⌘,)** choose the hardware: encode on the Media Engine or the CPU, and upscale on the
GPU (Lanczos), the fixed-function scaler hardware, or Apple's ML model. While a file converts, a
monitor shows speed, time left, GPU load and the app's CPU use. macOS doesn't expose Media Engine
load to apps, so encoder speed is the gauge for it.

Requires macOS 26 and Xcode 26 (Swift 6.2).

**Removing originals** (off unless turned on in Settings): every new file is also checked
(`OutputCheck`: streams, then a full decode on the Media Engine) before it gets its real name. Review Originals
then moves originals of checked files into `Convertor Originals` at the top of the same drive, with a
`Record.txt` there and `originals.json` in Application Support for Put Back. The rules are in `Originals.verdict`
(ConverterCore, tested in `OriginalsTests`). Convertor never deletes a movie.

**Help (⌘?)** is a macOS Help Book in `Support/Convertor.help`: plain HTML pages in `Contents/Resources/en.lproj`,
shared style and images in `Contents/Resources/shrd`. The Xcode project copies it into the app and builds its
search index with `hiutil` (build phase "Index Help Book"). The anchors the app opens (`HelpBook.Topic` in
`HelpView.swift`) and the links between pages are checked by `HelpBookTests`. If Help shows an old version
after a change, run `hiutil -P` to clear macOS's help cache.

## Command-line test bench

`hevcconvert` drives the same engine (`ConverterCore`) from the terminal.

```sh
xcodebuild -project Convertor.xcodeproj -scheme hevcconvert -configuration Release \
  -derivedDataPath ~/Library/Developer/Xcode/DerivedData/Convertor-mac build
~/Library/Developer/Xcode/DerivedData/Convertor-mac/Build/Products/Release/hevcconvert ~/Movies/clip.mp4                      # 4K, Lanczos on the GPU
~/Library/Developer/Xcode/DerivedData/Convertor-mac/Build/Products/Release/hevcconvert ~/Movies/clip.mp4 --scaler ml          # 4K, Apple ML super resolution (slow)
~/Library/Developer/Xcode/DerivedData/Convertor-mac/Build/Products/Release/hevcconvert ~/Movies/clip.mp4 --keep-size          # HEVC only, same size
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
3. **Encode** HEVC with `AVAssetWriter`, requiring the hardware encoder (constant quality, 10-bit; SDR as
   BT.709, HDR10 and HLG as BT.2020 with their mastering information).
4. **Audio** is copied untouched when the container can hold it; otherwise it is encoded to AAC with
   every channel kept (5.1 stays 5.1). See Help › Audio.
5. **Chapters, tags, cover and track names** are read from the original with ffprobe (`SourceInfo`). Chapters and
   subtitles go in with one FFmpeg stream copy after encoding (`FFmpeg.embed`), which rewrites the file.
6. **Picture subtitles** (VobSub, PGS) are taken out with ffprobe, decoded in Swift (`PictureSubtitles.swift`) and read
   by Vision (`PictureSubtitleReader.swift`) while the film encodes, then added like any other text subtitle.

## Speed (M5 Ultra, 20 s of 1080p, step 1 test)

| Mode | Speed |
| --- | --- |
| HEVC, same size | 248 fps |
| 4K, Lanczos | 67 fps |
| 4K, Apple ML | 1.3 fps |

The Media Engine encoder is the limit for 4K (4× the pixels of 1080p), so Lanczos is nearly free.
Apple's ML upscaler only supports 4× on this Mac, so 1080p goes to 8K and back down; it is not
used by the app's presets.

## Known limits of the prototype

- Dolby Vision: the HDR10, HLG or SDR picture inside the file is kept; only iPhone movies (profile 8.4) can
  stay Dolby Vision. Files with nothing but Dolby Vision (profile 5) are skipped. HDR10+ becomes HDR10.
- Picture subtitles (PGS, VobSub) are read with macOS text recognition, so a letter can be wrong now and then, and
  their position and italics are lost. DVB picture subtitles, and languages Vision can't read, are dropped.

---

Convertor is made by **Capricorn Labs**, designed in Switzerland by René Nessler.
