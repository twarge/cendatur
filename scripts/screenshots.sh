#!/bin/zsh
# Regenerates Cendatur's screenshots, light and dark.
#
#   scripts/screenshots.sh [-o <folder>] [--no-build] [--install] [macos] [iphone] [ipad]
#
# Each run builds the app and captures, in both appearances:
#
#   macos    Main, a scan in progress; Review, a saved scan open in the
#            sidebar; and Settings. These files keep the names the page has
#            always used (Cendatur-Main.png and so on), which name no platform.
#   iphone   Setup, a scanner found on the network; Home, the scanner ready
#            above the saved scans; and Scan, a scan in progress. In a
#            simulator of their own (Cendatur-iPhone-Home.png and so on).
#   ipad     The same three on an iPad (Cendatur-iPad-Home.png and so on).
#
# Pages come from no scanner. In screenshot mode the app has a fake one that
# makes documents from the sample pages in scripts/screenshots/pages, each
# dated from its folder's name, so every run shows the same scans with the
# same names and dates. The pages are made up, every word and picture, by
# scripts/screenshots/make-pages.swift; run it again only to change them.
# Sources/Cendatur/ScreenshotMode.swift explains the launch arguments. The
# copy of the app the shots are taken with reaches for no USB device, no
# network and no iCloud, and saves its scans in its own container.
#
# With --install the images go into docs/screenshots/ as AVIF, where
# README.md (Cendatur's web page) shows them. scripts/screenshots/kit.sh has
# the rest: the options, where files go, and what the Mac shots need.
# `make screenshots` runs it with --install.
#
# Every shot the page has is made here; none is kept by hand.
set -euo pipefail
cd "${0:A:h}/.."

APP=Cendatur
PLATFORMS=(macos iphone ipad)
source scripts/screenshots/kit.sh
kit_start "$@"

APPEARANCES=(light dark)
BUNDLE_ID=com.twarge.snapscan       # the project's, from before the rename
DERIVED=build/ScreenshotsDerivedData
PAGES=$PWD/scripts/screenshots/pages
# What the scanner calls itself over USB, as the window's subtitle shows it.
# It is given here, not built into the app.
SCANNER="FUJITSU ScanSnap iX500"
# What it calls itself on Wi-Fi: its model and a made-up serial number.
WIFI_SCANNER="iX500-A0XX010700"

# shot name : view : window size in points. The names are the ones README.md
# shows.
SHOTS=("Main:main:1180x760" "Review:review:1180x760" "Settings:settings:600x1560")

# Cendatur-<shot>[-dark].png: kit_name would put a platform in the name.
shot_name() {  # shot look
    print -n -- "$APP-$1"
    [[ $2 == dark ]] && print -n -- "-dark"
    print -n .png
}

if kit_wants iphone || kit_wants ipad; then
    if (( KIT_BUILD )); then
        kit_step "Building for iOS"
        # Release: a debug build takes a minute to make the documents' PDFs.
        xcodebuild -project Cendatur.xcodeproj -scheme Cendatur -configuration Release \
            -destination 'generic/platform=iOS Simulator' -derivedDataPath $DERIVED CODE_SIGNING_ALLOWED=NO -quiet build
    fi
    for entry in "iPhone:iPhone 17 Pro" "iPad:iPad Pro 13-inch (M5)"; do
        IFS=: read -r platform type <<< "$entry"
        kit_wants ${platform:l} || continue
        udid=$(kit_sim $type)
        for look in $APPEARANCES; do
            # Afresh for each: an iPad shows the list behind the Setup sheet,
            # which mustn't have the scans of the shots before.
            kit_sim_install $udid $DERIVED/Build/Products/Release-iphonesimulator/Cendatur.app
            # The simulator's app reads the pages from its own container.
            sim_pages=$(kit_sim_data $udid $BUNDLE_ID)/Library/ScreenshotPages
            ditto "$PAGES" "$sim_pages"
            kit_sim_appearance $udid $look
            for shot in Setup:setup Home:home Scan:scan; do
                IFS=: read -r name view <<< "$shot"
                kit_step "$platform $look $name"
                kit_sim_shot $udid $BUNDLE_ID "$(kit_name $platform $name $look)" $type -- \
                    -ScreenshotMode YES -ScreenshotView $view -ScreenshotPages "$sim_pages" \
                    -ScreenshotScanner "$WIFI_SCANNER" -AppleLanguages '(en)' -AppleLocale en_US
            done
        done
        xcrun simctl shutdown $udid
    done
fi

# The rest is the Mac's.
if ! kit_wants macos; then
    kit_finish
    exit 0
fi

if (( KIT_BUILD )); then
    kit_step "Building for macOS"
    xcodebuild -project Cendatur.xcodeproj -scheme Cendatur -configuration Debug \
        -destination platform=macOS -derivedDataPath $DERIVED CODE_SIGNING_ALLOWED=NO -quiet build
fi
app=$(kit_mac_copy $DERIVED/Build/Products/Debug/Cendatur.app $BUNDLE_ID.screenshots)

# The Mac's turn, taken here rather than by kit_mac_lock: in KIT_VERSION=1
# that lock lets go the moment it is taken, since zsh runs an EXIT trap set
# inside a function when the function returns. Taken at the top level it
# holds until this script ends. Other apps' runs carry the same kit, so also
# wait while another app's screenshot copy is running.
waited=0
while true; do
    if lsappinfo info -only name "$(lsappinfo front)" | grep -q loginwindow; then
        kit_fail "the Mac is locked: the Mac shots need it unlocked"
    fi
    others=$(pgrep -fl '/build/screenshots-work/[^/]*\.app/Contents/MacOS/' | grep -v -F "$app/" || true)
    if [[ -z $others ]] && mkdir "$KIT_LOCK" 2>/dev/null; then
        break
    fi
    holder=$(cat "$KIT_LOCK/pid" 2>/dev/null || true)
    if [[ -n $holder ]] && ! kill -0 $holder 2>/dev/null; then
        rm -rf "$KIT_LOCK"
        continue
    fi
    (( waited++ == 0 )) && kit_step "Waiting for another app's screenshots to finish with the Mac"
    sleep 5
done
print $$ > "$KIT_LOCK/pid"
KIT_HAS_LOCK=1
trap 'rm -rf "$KIT_LOCK"' EXIT INT TERM

for look in $APPEARANCES; do
    for entry in $SHOTS; do
        IFS=: read -r name view size <<< "$entry"
        kit_step "macOS $look $name"
        # The pages folder is handed to the app by opening it, which is how
        # the sandboxed copy gets to read it. The Settings shot needs none.
        open_pages=()
        [[ $view != settings ]] && open_pages=(--open "$PAGES")
        # Without pipefail: kit_mac_shot's `pgrep | head` fails under it while
        # the app is still starting, and set -e would end the run with no
        # message. The fake scanner writes its PDFs after the window opens,
        # so give it a few seconds before looking for a still window.
        set +o pipefail
        KIT_SETTLE_DELAY=6 kit_mac_shot "$app" "$(shot_name $name $look)" $open_pages -- \
            -ScreenshotMode YES -ScreenshotView $view -ScreenshotPages "$PAGES" \
            -ScreenshotScanner "$SCANNER" -ScreenshotWindow $size -ScreenshotAppearance $look \
            -thumbnailSize '<real>260</real>' -AppleLanguages '(en)' -AppleLocale en_US \
            -NSTextInsertionPointBlinkPeriodOn 100000000 -NSTextInsertionPointBlinkPeriodOff 1
        set -o pipefail
    done
done

kit_finish
