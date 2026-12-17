#!/bin/bash
# Build, test, run, install and release the app on the Mac.
# The same script is in every Capricorn Labs app repo; only the settings below differ.
#
#   scripts/mac.sh build      Debug build, prints the warning count
#   scripts/mac.sh test       unit tests (Xcode test scheme and local Swift packages)
#   scripts/mac.sh run        Debug build, then opens the app
#   scripts/mac.sh install    Release build, copied to /Applications
#   scripts/mac.sh release    Release build signed with Developer ID (hardened runtime) and notarized, zip into Builds/
#                             (release --no-notarize: sign and zip only). Convertor isn't on the App Store.
#   scripts/mac.sh ffmpeg     builds the bundled FFmpeg once (downloads its ~11 MB source the first time)
#   scripts/mac.sh doctor     checks the folder layout (iCloud, Git database, Builds folder, FFmpeg)
#
# Build output stays out of iCloud, in ~/Library/Developer/Xcode/DerivedData/<App>-mac.

# ---- Settings for this app -------------------------------------------------------------
APP="Convertor"                           # product name (Convertor.app)
PROJECT="Convertor.xcodeproj"             # relative to the repo root
SCHEME="Convertor"
DESTINATION="platform=macOS,arch=arm64"   # iPhone apps: "generic/platform=iOS Simulator"
ARCHIVE_DESTINATION="generic/platform=macOS"  # iPhone apps: "generic/platform=iOS"
TEST_SCHEME="Convertor"                   # Xcode scheme with a test action; empty = none
PACKAGES=()                               # local Swift packages with tests, e.g. (mac/RoomyKit)
BUILDS_DIR=""                             # empty = "Builds" next to the repo folder
NOTARY_PROFILE="convertor-notary"         # xcrun notarytool keychain profile (see docs/RELEASE.md)
# -----------------------------------------------------------------------------------------

set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$HOME/Library/Developer/Xcode/DerivedData/$APP-mac"
BUILDS="${BUILDS_DIR:-$(dirname "$REPO")/Builds}"
LOG_DIR="$DERIVED/logs"
mkdir -p "$LOG_DIR"
cd "$REPO"

xcb() {
    # Runs xcodebuild, keeps the full log, shows errors and warnings, fails on a failed build.
    local log="$1"; shift
    if ! xcodebuild -project "$PROJECT" -derivedDataPath "$DERIVED" "$@" > "$log" 2>&1; then
        grep -E " error: |BUILD FAILED|ARCHIVE FAILED|TEST FAILED|EXPORT FAILED" "$log" | sort -u | head -40 || true
        echo "Failed. Full log: $log"
        exit 1
    fi
}

warnings() {
    local n
    # grep finds nothing on a clean build and returns 1, which set -e -o pipefail would treat as a failure.
    n=$({ grep " warning: " "$1" || true; } | { grep -v appintentsmetadataprocessor || true; } | sort -u | tee "$1.warnings" | wc -l | tr -d " ")
    if [ "$n" -gt 0 ]; then cat "$1.warnings"; fi
    echo "Warnings: $n"
}

build() {
    local config="$1" log="$LOG_DIR/build-$1.log"
    echo "Building $APP ($config)…"
    xcb "$log" -scheme "$SCHEME" -configuration "$config" -destination "$DESTINATION" build
    echo "BUILD SUCCEEDED ($config)"
    warnings "$log"
}

app_path() {
    echo "$DERIVED/Build/Products/$1/$APP.app"
}

case "${1:-}" in
build)
    build Debug
    ;;
test)
    ran=0
    if [ -n "$TEST_SCHEME" ]; then
        echo "Testing scheme $TEST_SCHEME…"
        xcb "$LOG_DIR/test.log" -scheme "$TEST_SCHEME" -destination "$DESTINATION" test
        echo "TESTS PASSED ($TEST_SCHEME)"; ran=1
    fi
    for pkg in ${PACKAGES[@]+"${PACKAGES[@]}"}; do
        echo "Testing package $pkg…"
        swift test --package-path "$REPO/$pkg" --scratch-path "$DERIVED/spm-$(basename "$pkg")"
        ran=1
    done
    if [ "$ran" -eq 0 ]; then echo "No unit tests are set up for $APP."; fi
    ;;
run)
    build Debug
    open "$(app_path Debug)"
    ;;
install)
    build Release
    if pgrep -xq "$APP"; then echo "Quit $APP first, then run install again."; exit 1; fi
    rm -rf "/Applications/$APP.app"
    ditto "$(app_path Release)" "/Applications/$APP.app"
    echo "Installed /Applications/$APP.app"
    ;;
release)
    build Release
    app="$(app_path Release)"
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
    if [ -x "$HOME/Library/Developer/$APP/ffmpeg/bin/ffmpeg" ]; then
        echo "FFmpeg:    $HOME/Library/Developer/$APP/ffmpeg (bundled into the app)"
    else
        echo "FFmpeg:    not built yet: run scripts/mac.sh ffmpeg (MKV support)"
    fi
    echo "Xcode:     $(xcodebuild -version | head -1)"
    [ -d "$REPO/$PROJECT" ] || { echo "Missing $PROJECT"; ok=0; }
    if [ "$ok" -eq 1 ]; then echo "Layout OK"; else echo "Layout needs attention"; exit 1; fi
    ;;
*)
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
