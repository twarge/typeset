#!/bin/zsh
# Regenerates Typeset's screenshots, light and dark, on the iPhone, the iPad
# and the Mac.
#
#   Scripts/screenshots.sh [-o <folder>] [--no-build] [--install] [iphone] [ipad] [macos]
#
# Each run builds the app and captures every shot below in both appearances.
# The shots are of the documents in Scripts/screenshots/documents:
# Typeset.typeset holds the sample a new document starts with, and the others
# are small ones made for one shot each. Nothing in them depends on the
# network (the sample's packages ship with the app), and the day shows only
# in the log's times, too small a change for --install to count, so a second
# run changes nothing in the repository. With --install the images go into
# docs/screenshots/ as AVIF, where README.md (Typeset's web page) shows them.
# Scripts/screenshots/kit.sh has the rest: the options, where files go, and
# what the Mac shots need. `make screenshots` runs it with --install.
#
# Three images in docs/screenshots are still made by hand, and have no dark
# version; they are the ones the website had:
#   - Typeset-iPad-Wide is in landscape, and nothing turns a simulator without
#     a window in Xcode 27 (simctl cannot, and iPadOS ignores an app's own
#     request). kit_frame already frames a landscape capture, for when
#     something can.
#   - Typeset-Document-Format and Typeset-Document-Show-Contents are of a
#     package in Finder, and of Finder's Show Package Contents, not of Typeset.
#
# The Mac's screen has to be unlocked for the Mac shots; the script stops
# with a message if it is not.
set -euo pipefail
cd "${0:A:h}/.."

APP=Typeset
PLATFORMS=(iphone ipad macos)
source Scripts/screenshots/kit.sh
kit_start "$@"

APPEARANCES=(light dark)
BUNDLE_ID=com.twarge.app.typeset
DERIVED=build/ScreenshotsDerivedData
DOCUMENTS=Scripts/screenshots/documents
IPHONE="iPhone 17 Pro"                    # 1206x2622, the App Store's 6.3-inch size
IPAD="iPad Pro 13-inch (M5)"              # 2064x2752, the App Store's 13-inch size

# One shot per line: name | document | arguments. An empty name is the main
# shot; the names are the ones README.md shows. The arguments are described in
# Sources/TypesetApp/ScreenshotMode.swift; the -appearance.theme and
# -workspace ones are the app's own settings. On the Mac the arguments start
# with the window's size in points.
MAC_SHOTS=(
    "|Typeset.typeset|1020x708"
    "Tall|Typeset.typeset|1040x1360 -ScreenshotSidebar outline -workspace.splitBehavior automatic"
    "Sidebar-Files|Typeset.typeset|1020x904 -ScreenshotSidebar files"
    "Sidebar-Outline|Typeset.typeset|1020x904 -ScreenshotSidebar outline"
    "Sidebar-References|References.typeset|1020x904 -ScreenshotSidebar references"
    "Log|Warnings and Errors.typeset|920x520 -ScreenshotLog YES"
    "DistractionFree|Typeset.typeset|1020x708 -workspace.windowChrome none"
    "Suggestion|Suggestion/Language server.typeset|650x400 -ScreenshotPanes source -ScreenshotCaret #tw -ScreenshotComplete YES"
    "Signature|Signature/Language server.typeset|700x600 -ScreenshotPanes source -ScreenshotCaret #figure("
)
IPHONE_SHOTS=(
    "Code|Typeset|-ScreenshotPanes source"
    "Files|Typeset|-ScreenshotPanes source -ScreenshotSidebar files"
    "Preview|Typeset|-ScreenshotPanes preview"
)
IPAD_SHOTS=(
    "Tall|Typeset|-ScreenshotSidebar outline"
)
# The sidebar shots are its column alone: this much of the window's left
# edge, in points (the sidebar opens 320 points wide).
SIDEBAR_WIDTH=320

# The status bar's clock with a fixed date, which an iPad shows beside the
# time. simctl takes only this spelling: fractional seconds, and the zone
# with a colon.
STATUS_TIME=$(date -j -f %Y-%m-%dT%H:%M:%S 2026-01-13T09:41:00 +%Y-%m-%dT%H:%M:%S.000%z | sed -E 's/([0-9]{2})$/:\1/')

# --- iPhone and iPad -----------------------------------------------------------

if kit_wants iphone || kit_wants ipad; then
    if (( KIT_BUILD )); then
        kit_step "Building for the iOS Simulator"
        xcodebuild -project Typeset.xcodeproj -scheme Typeset -configuration Debug \
            -destination 'generic/platform=iOS Simulator' -derivedDataPath $DERIVED -quiet build
    fi
fi

# sim_shot <udid> <out file> <device type> <document> <arguments...>
# kit_sim_shot, but for a document app. Each launch starts as a first launch
# does, from the document browser, with a fresh copy of the document in the
# app's tmp/Screenshots: iOS would otherwise reopen the last document itself.
# The app opens the copy and notes in tmp/ScreenshotReady when it has
# compiled it; only then does the capture look for a still screen, since the
# browser and the blank window before it can stand still for seconds. The
# simulator's Files service now and then stalls a launch; that launch is
# made again.
sim_shot() {
    local udid=$1 out=$2 type=$3 document=$4; shift 4
    local data=$(kit_sim_data $udid $BUNDLE_ID) attempt waited ready
    for attempt in 1 2 3; do
        xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
        rm -rf "$data/Library/Saved Application State" "$data/tmp/ScreenshotReady" "$data/tmp/Screenshots"
        mkdir -p "$data/tmp/Screenshots"
        cp -R "$DOCUMENTS/$document.typeset" "$data/tmp/Screenshots/"
        xcrun simctl launch $udid $BUNDLE_ID -ScreenshotMode YES -ScreenshotDocument "$document" "$@" >/dev/null \
            || kit_fail "could not launch $BUNDLE_ID"
        for waited in {1..120}; do
            [[ -f $data/tmp/ScreenshotReady ]] && break
            sleep 1
        done
        if [[ -f $data/tmp/ScreenshotReady ]]; then
            ready=$(stat -f %Fm "$data/tmp/ScreenshotReady")
            KIT_UDID=$udid
            KIT_SETTLE_DELAY=3 kit_settle "$KIT_OUT/capture/$out" _kit_sim_capture
            # iOS can tear the scene down and open the document again in the
            # same process, mostly just after an appearance switch; the app
            # then takes the marker away, and the copy it opens again can
            # come up without its sidebar. Such a capture is made again.
            if [[ $(stat -f %Fm "$data/tmp/ScreenshotReady" 2>/dev/null) == $ready ]]; then
                kit_frame "$KIT_OUT/capture/$out" "$type" "$KIT_OUT/web/$out"
                return 0
            fi
            kit_warn "$document was opened again while $out was captured; trying again"
            continue
        fi
        kit_warn "$document had not opened after two minutes for $out; trying again"
    done
    kit_fail "$document never opened for $out"
}

# sim_shots <platform> <device type> <shot>...
sim_shots() {
    local platform=$1 type=$2; shift 2
    local udid entry name document arguments look
    kit_step "Preparing $APP Screenshots ($type)"
    udid=$(kit_sim "$type")
    xcrun simctl status_bar $udid override --time "$STATUS_TIME"
    kit_sim_install $udid $DERIVED/Build/Products/Debug-iphonesimulator/Typeset.app
    for look in $APPEARANCES; do
        # Switched with the app closed, and given time to finish redrawing:
        # an app launched straight after the switch can stay black.
        xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
        kit_sim_appearance $udid $look
        sleep 10
        for entry in "$@"; do
            IFS='|' read -r name document arguments <<< "$entry"
            kit_step "$platform $look ${name:-main}"
            sim_shot $udid "$(kit_name $platform "$name" $look)" "$type" "$document" ${(s: :)arguments}
        done
    done
    xcrun simctl terminate $udid $BUNDLE_ID 2>/dev/null || true
    kit_sim_appearance $udid light
    xcrun simctl shutdown $udid 2>/dev/null || true
}

kit_wants iphone && sim_shots iPhone "$IPHONE" $IPHONE_SHOTS
kit_wants ipad && sim_shots iPad "$IPAD" $IPAD_SHOTS

# --- Mac ---------------------------------------------------------------------------

if kit_wants macos; then
    if (( KIT_BUILD )); then
        kit_step "Building for macOS"
        xcodebuild -project Typeset.xcodeproj -scheme Typeset -configuration Debug -destination platform=macOS \
            -derivedDataPath $DERIVED CODE_SIGNING_ALLOWED=NO -quiet build
    fi
    # The kit's Mac lock, taken here: kit_mac_lock (KIT_VERSION=1) sets its
    # EXIT trap inside a function, and zsh runs such a trap as the function
    # returns, which would let the lock go at once. Set at the top level, the
    # trap holds the lock until the script exits.
    until mkdir "$KIT_LOCK" 2>/dev/null; do
        holder=$(cat "$KIT_LOCK/pid" 2>/dev/null || true)
        [[ -n $holder ]] && ! kill -0 $holder 2>/dev/null && rm -rf "$KIT_LOCK" && continue
        (( ${waiting:-0} )) || kit_step "Waiting for another app's screenshots to finish with the Mac"
        waiting=1
        sleep 2
    done
    print $$ > "$KIT_LOCK/pid"
    KIT_HAS_LOCK=1
    trap 'rm -rf "$KIT_LOCK"' EXIT INT TERM

    # A locked screen puts loginwindow in front, and the kit then throws
    # every capture away.
    [[ $(lsappinfo info -only name "$(lsappinfo front)") != *loginwindow* ]] \
        || kit_fail "the Mac's screen is locked: unlock it and run '${0:t} --no-build macos'"

    # The documents are copied, so that what the app saves stays out of the
    # repository; the app opens each as Finder would hand it over.
    rm -rf "$KIT_WORK/documents"
    cp -R $DOCUMENTS "$KIT_WORK/documents"
    # Hide each package's extension, as Finder does for a document made in
    # Typeset, so that the window titles read "Typeset", not "Typeset.typeset".
    for package in "$KIT_WORK"/documents/**/*.typeset(/N); do
        SetFile -a E "$package"
    done
    app=$(kit_mac_copy $DERIVED/Build/Products/Debug/Typeset.app $BUNDLE_ID.screenshots)
    for look in $APPEARANCES; do
        for entry in $MAC_SHOTS; do
            IFS='|' read -r name document arguments <<< "$entry"
            words=(${(s: :)arguments})
            out=$(kit_name macOS "$name" $look)
            kit_step "macOS $look ${name:-main}"
            # A caret that blinks would never give three frames alike.
            kit_mac_shot "$app" "$out" --open "$KIT_WORK/documents/$document" -- \
                -ScreenshotMode YES -ScreenshotWindow $words[1] $words[2,-1] -appearance.theme $look \
                -NSTextInsertionPointBlinkPeriodOn 100000000 -NSTextInsertionPointBlinkPeriodOff 1
            if [[ $name == Sidebar-* ]]; then
                for file in "$KIT_OUT/capture/$out" "$KIT_OUT/web/$out"; do
                    magick "$file" -crop $(( SIDEBAR_WIDTH * 2 ))x+0+0 +repage "$file"
                done
            fi
        done
    done
    # The copy claims .typeset packages and .typ files, as Typeset does: take
    # it out of Launch Services so that Finder never offers it for them.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
        -u "$app" 2>/dev/null || true
fi

kit_finish
