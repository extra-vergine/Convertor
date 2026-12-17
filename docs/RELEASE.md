# Releasing Convertor

Convertor is for René's own Macs (and a second one at home), so it is distributed as a zipped app, not through the
Mac App Store. It is not sandboxed: it reads and writes movies anywhere on external drives, runs the bundled FFmpeg
and reads the hardware counters for the monitor.

## One-time setup

1. Build the bundled FFmpeg once: `scripts/mac.sh ffmpeg` (downloads the ~11 MB FFmpeg source the first time; LGPL,
   no external libraries). It lives in `~/Library/Developer/Convertor/ffmpeg`, outside the repo and iCloud.
2. Optional, for a build that opens on any Mac without a warning: with a paid Apple Developer account, Xcode ▸
   Settings ▸ Accounts creates a **Developer ID Application** certificate, and an app-specific password is stored once:
   `xcrun notarytool store-credentials convertor-notary --apple-id <your Apple ID> --team-id <TEAMID>`

## Each release

1. Raise the version (e.g. 0.2) and the build number: Convertor target ▸ General ▸ Identity in Xcode.
   (In Xcode these are the Convertor target's Version and Build; `Support/Info.plist` reads them from there:
   `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Convertor.xcodeproj`.)
2. `scripts/mac.sh release` builds the Release app, signs it (Developer ID with the hardened runtime if the
   certificate is there, otherwise ad hoc), notarizes and staples it when the `convertor-notary` profile exists,
   and saves `Convertor-<version>-(<build>)-<commit>.zip` in `Builds/` next to the repo.
   `scripts/mac.sh release --no-notarize` skips the notary step.
3. On the other Mac: unzip, move Convertor.app to /Applications. An ad-hoc build needs a right-click ▸ Open the first
   time (or System Settings ▸ Privacy & Security ▸ Open Anyway).

To check a Developer ID build: `spctl -a -vv Convertor.app` should say "accepted, source=Notarized Developer ID".

Company name: Convertor is made by **Capricorn Labs**. The copyright line (`NSHumanReadableCopyright` in
`Support/Info.plist`) shows in Finder ▸ Get Info; the About window and Help show the Capricorn Labs mark.

## Notes

- App ID `com.capricornlabs.convertor`. Settings are in its preferences; the queue is in
  `~/Library/Application Support/Convertor/queue.json`, the log in `~/Library/Logs/Convertor/Convertor.log`,
  temporary MKV copies in `~/Library/Caches/Convertor`.
- Pull requests are built on the Mac with `scripts/mac.sh build` and `scripts/mac.sh test` (0 warnings) before
  they are merged.
