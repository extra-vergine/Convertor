#!/bin/bash
# Build, test, run, install and release the app on the Mac.
# The same script is in every Capricorn Labs app repo; only the settings below differ.
# Convertor is a Swift package (no .xcodeproj), so this copy uses swift build instead of xcodebuild.
#
#   scripts/mac.sh build      Debug build of the app and hevcconvert, prints the warning count
#   scripts/mac.sh test       unit tests (swift test)
#   scripts/mac.sh run        Debug build, then opens the app
#   scripts/mac.sh install    Release build, copied to /Applications
#   scripts/mac.sh release    Release build, signed (Developer ID if available) and notarized, zip into Builds/
#                             (release --no-notarize: sign and zip only)
#   scripts/mac.sh ffmpeg     builds the bundled FFmpeg once (downloads its ~11 MB source the first time)
#   scripts/mac.sh doctor     checks the folder layout (iCloud, Git database, Builds folder, FFmpeg)
#
# Build output stays out of iCloud, in ~/Library/Developer/Xcode/DerivedData/<App>-mac.

# ---- Settings for this app -------------------------------------------------------------
APP="Convertor"                           # product name (Convertor.app)
PRODUCT="Convertor"                       # SwiftPM executable product of the app
BUILDS_DIR=""                             # empty = "Builds" next to the repo folder
NOTARY_PROFILE="convertor-notary"         # xcrun notarytool keychain profile (see docs/RELEASE.md)
# -----------------------------------------------------------------------------------------

set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$HOME/Library/Developer/Xcode/DerivedData/$APP-mac"
SPM="$DERIVED/spm"
BUILDS="${BUILDS_DIR:-$(dirname "$REPO")/Builds}"
LOG_DIR="$DERIVED/logs"
export CONVERTOR_FFMPEG_ROOT="${CONVERTOR_FFMPEG_ROOT:-$HOME/Library/Developer/$APP/ffmpeg}"
mkdir -p "$LOG_DIR"
cd "$REPO"

sb() {
    # Runs swift build/test, keeps the full log, shows errors, fails on a failed build.
    local log="$1"; shift
    if ! swift "$@" --scratch-path "$SPM" > "$log" 2>&1; then
        grep -E "error:|failed|FAILED" "$log" | sort -u | head -40 || true
        echo "Failed. Full log: $log"
        exit 1
    fi
}

warnings() {
    local n
    # grep finds nothing on a clean build and returns 1, which set -e -o pipefail would treat as a failure.
    n=$({ grep " warning: " "$1" || true; } | sort -u | tee "$1.warnings" | wc -l | tr -d " ")
    if [ "$n" -gt 0 ]; then cat "$1.warnings"; fi
    echo "Warnings: $n"
}

build() {
    local config="$1" log="$LOG_DIR/build-$1.log"
    echo "Building $APP ($config)…"
    sb "$log" build -c "$config"
    echo "BUILD SUCCEEDED ($config)"
    warnings "$log"
    scripts/make-app.sh "$(swift build -c "$config" --scratch-path "$SPM" --show-bin-path)" "$(app_path "$config")"
}

app_path() {
    echo "$DERIVED/Build/Products/$1/$APP.app"
}

case "${1:-}" in
build)
    build debug
    ;;
test)
    if [ -d "$REPO/Tests" ]; then
        echo "Testing…"
        sb "$LOG_DIR/test.log" test
        tail -3 "$LOG_DIR/test.log"
        echo "TESTS PASSED"
        warnings "$LOG_DIR/test.log"
    else
        echo "No unit tests are set up for $APP."
    fi
    ;;
run)
    build debug
    open "$(app_path debug)"
    ;;
install)
    build release
    if pgrep -xq "$APP"; then echo "Quit $APP first, then run install again."; exit 1; fi
    rm -rf "/Applications/$APP.app"
    ditto "$(app_path release)" "/Applications/$APP.app"
    echo "Installed /Applications/$APP.app"
    ;;
release)
    build release
    app="$(app_path release)"
    # Sign by the certificate's SHA-1: codesign can't find a name with an accent such as "René" by name.
    line=$(security find-identity -v -p codesigning 2>/dev/null | grep '"Developer ID Application' | head -1 || true)
    identity=$(echo "$line" | awk '{print $2}')
    if [ -n "$identity" ]; then
        echo "Signing with $(echo "$line" | cut -d '"' -f 2) (hardened runtime)…"
        for tool in "$app/Contents/MacOS/ffmpeg" "$app/Contents/MacOS/ffprobe"; do
            if [ -f "$tool" ]; then codesign --force --options runtime --timestamp --sign "$identity" "$tool"; fi
        done
        codesign --force --options runtime --timestamp --sign "$identity" "$app"
    else
        echo "No Developer ID certificate: the build stays ad-hoc signed (fine on your own Macs)."
    fi
    info="$app/Contents/Info.plist"
    version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info")
    number=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$info")
    commit=$(git rev-parse --short HEAD)
    if [ -n "$identity" ] && [ "${2:-}" != "--no-notarize" ]; then
        if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
            upload="$DERIVED/$APP-notarize.zip"
            ditto -c -k --keepParent "$app" "$upload"
            echo "Notarizing (takes a few minutes)…"
            xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" --wait
            xcrun stapler staple "$app"
        else
            echo "No notary profile \"$NOTARY_PROFILE\" yet (docs/RELEASE.md): signed but not notarized."
        fi
    fi
    mkdir -p "$BUILDS"
    zip="$BUILDS/$APP-$version-($number)-$commit.zip"
    rm -f "$zip"
    ditto -c -k --keepParent "$app" "$zip"
    echo "Saved $zip"
    ;;
ffmpeg)
    scripts/build-ffmpeg.sh
    ;;
doctor)
    ok=1
    echo "Repo:      $REPO"
    case "$REPO" in
        *"/Mobile Documents/com~apple~CloudDocs/Projects/"*) echo "           in the iCloud Projects folder: good" ;;
        *) echo "           NOT in the iCloud Projects folder"; ok=0 ;;
    esac
    if [ -f "$REPO/.git" ]; then
        gitdir=$(git rev-parse --absolute-git-dir)
        echo "Git data:  $gitdir"
        case "$gitdir" in
            *"/Mobile Documents/"*) echo "           inside iCloud: should be outside"; ok=0 ;;
            *) echo "           outside iCloud: good" ;;
        esac
    elif [ -d "$REPO/.git" ]; then
        echo "Git data:  $REPO/.git (inside iCloud: should be moved out, see CLAUDE.md)"; ok=0
    fi
    for stray in .build build Vendor; do
        if [ -e "$REPO/$stray" ]; then echo "Build output in iCloud: $REPO/$stray (delete it; builds go to $DERIVED)"; ok=0; fi
    done
    echo "Builds:    $BUILDS"
    echo "Swift:     $(swift --version 2>&1 | head -1)"
    if [ -x "$CONVERTOR_FFMPEG_ROOT/bin/ffmpeg" ]; then
        echo "FFmpeg:    $CONVERTOR_FFMPEG_ROOT (bundled into the app)"
    else
        echo "FFmpeg:    not built yet: run scripts/mac.sh ffmpeg (MKV support)"
    fi
    if [ "$ok" -eq 1 ]; then echo "Layout OK"; else echo "Layout needs attention"; exit 1; fi
    ;;
*)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
