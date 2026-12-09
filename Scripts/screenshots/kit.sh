# Twarge screenshot kit: what every app's scripts/screenshots.sh shares.
# It is written for zsh under `set -euo pipefail`.
#
# The same file, with window-id.swift, frame-device.swift and
# Screenshots.entitlements beside it, sits in each app's scripts/screenshots/.
# Change it in one app and copy it to the others; KIT_VERSION says which copy
# is which.
#
# An app's scripts/screenshots.sh sets APP (the name in the file names, such
# as "Wye") and PLATFORMS (the ones it can capture), sources this file, calls `kit_start "$@"`, and then
# captures each shot with kit_mac_shot or kit_sim_shot, naming the file with
# kit_name. Files go to $KIT_OUT/capture (as captured) and $KIT_OUT/web (for
# the website: devices in their bezel), named
#
#     <APP>-<platform>[-<shot>][-dark].png
#
# so that the light and the dark image of a shot differ only by "-dark".
#
# Options every app's script takes:
#   -o <folder>          where the images go (build/screenshots)
#   --no-build           use the last build
#   --install            convert the web images to AVIF in docs/screenshots/,
#                        where the README (the app's web page) shows them,
#                        leaving alone any whose picture has not changed
#   <platform> ...       only these: macos, iphone, ipad, iphoneduo, watch
#
# The Mac shots need Screen Recording permission for whatever runs the script,
# and the Mac to themselves: the app comes to the front for a few seconds per
# shot. Runs of different apps take turns at the Mac through a lock; their
# simulators work side by side.

KIT_VERSION=2
KIT=${${(%):-%x}:A:h}     # this file's folder: scripts/screenshots
KIT_LOCK=/tmp/twarge-screenshots-mac.lock

kit_step() { print -P "%B==> $*%b"; }
kit_warn() { print -u2 -P "%Bwarning:%b $*"; }
kit_fail() { print -u2 -P "%Berror:%b $*"; exit 1; }

# Reads the common options and gets the folders and tools ready.
kit_start() {
    KIT_OUT=build/screenshots
    KIT_BUILD=1
    KIT_INSTALL=""
    local -a chosen
    while (( $# )); do
        case $1 in
            -o) KIT_OUT=$2; shift 2 ;;
            --no-build) KIT_BUILD=0; shift ;;
            --install) KIT_INSTALL=1; shift ;;
            -h|--help) sed -n '2,/^set -/p' "$0" | sed 's/^# \{0,1\}//;/^set -/d'; exit 0 ;;
            *)
                (( ${PLATFORMS[(Ie)$1]} )) || kit_fail "unknown option or platform: $1 (this app has: $PLATFORMS)"
                chosen+=$1; shift ;;
        esac
    done
    (( ${#chosen} )) && PLATFORMS=($chosen)

    KIT_WORK=build/screenshots-work
    mkdir -p "$KIT_OUT/capture" "$KIT_OUT/web" "$KIT_WORK/bin"
    KIT_OUT=${KIT_OUT:A} KIT_WORK=${KIT_WORK:A}
    command -v magick >/dev/null || kit_fail "ImageMagick is needed: brew install imagemagick"
    local tool
    for tool in window-id frame-device; do
        [[ -f $KIT/$tool.swift ]] || kit_fail "no $KIT/$tool.swift"
        if [[ ! -x $KIT_WORK/bin/$tool || $KIT/$tool.swift -nt $KIT_WORK/bin/$tool ]]; then
            swiftc -O -o "$KIT_WORK/bin/$tool" "$KIT/$tool.swift" || kit_fail "could not compile $tool.swift"
        fi
    done
}

kit_wants() { (( ${PLATFORMS[(Ie)$1]} )); }

# kit_name <platform> <shot> <light|dark>: e.g. Wye-iPhone-Diff-dark.png
kit_name() {
    local platform=$1 shot=$2 look=$3
    print -n -- "$APP-$platform${shot:+-$shot}"
    [[ $look == dark ]] && print -n -- "-dark"
    print -n .png
}

# kit_settle <file> <capture command>: waits until `<capture command> <file>`
# gives the same picture three times running, so the app has finished
# launching, loading and animating, and leaves that picture in <file>. A
# blank frame (a launch screen, or an empty window below the status bar)
# never counts; a capture command that fails
# (returns non-zero) starts the count again.
kit_settle() {
    local file=$1 capture=$2 previous="" current same=0 attempt
    sleep ${KIT_SETTLE_DELAY:-2}
    for attempt in {1..60}; do
        sleep 0.7
        $capture "$file.tmp.png" 2>/dev/null || { previous=""; same=0; continue }
        # Blank but for a status bar or title bar: still launching.
        if (( $(magick "$file.tmp.png" -gravity south -crop 100%x88%+0+0 +repage \
                -format '%[fx:standard_deviation < 0.01]' info: 2>/dev/null) )); then
            previous="" same=0
            continue
        fi
        current=$(magick "$file.tmp.png" rgba:- 2>/dev/null | md5)
        if [[ $current == $previous ]]; then
            if (( ++same >= 2 )); then
                mv "$file.tmp.png" "$file"
                return 0
            fi
        else
            same=0
        fi
        previous=$current
    done
    kit_warn "${file:t} never settled; keeping the last capture"
    [[ -f $file.tmp.png ]] && mv "$file.tmp.png" "$file"
}

# --- macOS ---------------------------------------------------------------------

# kit_mac_copy <built .app> <bundle id>: prints the path of a copy of the app
# under a bundle ID of its own, signed for this Mac only with sandbox-only
# entitlements, so it runs in a container of its own and the copy of the app
# you use keeps its documents, windows and settings. Extensions are left out.
kit_mac_copy() {
    local built=$1 id=$2 copy=$KIT_WORK/${1:t}
    [[ -d $built ]] || kit_fail "no app at $built: build first, or drop --no-build"
    rm -rf "$copy"
    ditto "$built" "$copy"
    rm -rf "$copy/Contents/PlugIns" "$copy/Contents/Extensions" "$copy/Contents/Library/LoginItems"
    plutil -replace CFBundleIdentifier -string "$id" "$copy/Contents/Info.plist"
    codesign --force --deep --sign - --entitlements "${KIT_ENTITLEMENTS:-$KIT/Screenshots.entitlements}" \
        "$copy" 2>/dev/null || kit_fail "could not sign $copy"
    print -n -- "$copy"
}

# Takes the Mac for one app's run at a time; the lock is let go on exit.
kit_mac_lock() {
    [[ -n ${KIT_HAS_LOCK:-} ]] && return
    local waited=0
    until mkdir "$KIT_LOCK" 2>/dev/null; do
        local holder=$(cat "$KIT_LOCK/pid" 2>/dev/null)
        if [[ -n $holder ]] && ! kill -0 $holder 2>/dev/null; then
            rm -rf "$KIT_LOCK"
            continue
        fi
        (( waited++ == 0 )) && kit_step "Waiting for another app's screenshots to finish with the Mac"
        sleep 2
    done
    print $$ > "$KIT_LOCK/pid"
    KIT_HAS_LOCK=1
    trap 'rm -rf "$KIT_LOCK"' EXIT INT TERM
}

# kit_mac_shot <app copy> <out file> [--open <document>] [-- <launch arguments>]
# Launches the copy afresh (opening <document> with it, which is how a
# sandboxed app gets to read a file outside its container), waits for its
# window to settle while the app is in front, captures the window without its
# shadow, and quits the app. The file goes to capture/ and web/.
kit_mac_shot() {
    local app=$1 out=$2; shift 2
    local document=""
    [[ ${1:-} == --open ]] && { document=$2; shift 2 }
    [[ ${1:-} == -- ]] && shift
    kit_mac_lock
    local executable=$app/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist")
    pkill -f "$executable" 2>/dev/null && sleep 1
    open -n -F -a "$app" ${document:+"$document"} --args "$@" \
        -ApplePersistenceIgnoreState YES -NSQuitAlwaysKeepsWindows NO
    KIT_PID=""
    local tries
    for tries in {1..80}; do
        KIT_PID=$(pgrep -f "$executable" | head -1)
        [[ -n $KIT_PID ]] && "$KIT_WORK/bin/window-id" $KIT_PID >/dev/null 2>&1 && break
        sleep 0.25
    done
    [[ -n $KIT_PID ]] || kit_fail "${app:t} did not open a window"
    KIT_APP=$app
    kit_settle "$KIT_OUT/capture/$out" _kit_mac_capture
    kill $KIT_PID 2>/dev/null || true
    cp "$KIT_OUT/capture/$out" "$KIT_OUT/web/$out"
}

_kit_in_front() { [[ $(lsappinfo info -only pid "$(lsappinfo front)" | tr -dc 0-9) == $KIT_PID ]]; }

# An inactive window draws differently (grey buttons and selection): bring
# the app back if something took the front, and throw away a capture made
# while it was not there.
_kit_mac_capture() {
    _kit_in_front || { open -a "$KIT_APP"; return 1 }
    local window=$("$KIT_WORK/bin/window-id" $KIT_PID | cut -d' ' -f1)
    [[ -n $window ]] || return 1
    screencapture -x -o -l $window "$1" || return 1
    _kit_in_front || { rm -f "$1"; return 1 }
}

# --- Simulators -----------------------------------------------------------------

# kit_sim <device type>: prints the UDID of this app's own simulator of that
# type ("<APP> Screenshots (<type>)"), made if it is missing, booted, with the
# status bar at 9:41 and full.
kit_sim() {
    local type=$1 name="$APP Screenshots ($1)" udid
    udid=$(xcrun simctl list devices -j | python3 -c '
import json, sys
for devices in json.load(sys.stdin)["devices"].values():
    for device in devices:
        if device["name"] == sys.argv[1] and device["isAvailable"]:
            print(device["udid"]); raise SystemExit' "$name")
    if [[ -z $udid ]]; then
        udid=$(xcrun simctl create "$name" "$type") || kit_fail "could not create a simulator of type $type"
    fi
    xcrun simctl boot $udid 2>/dev/null || true
    xcrun simctl bootstatus $udid -b >/dev/null
    # 9:41 on Tuesday 9 January, so the date an iPad shows beside the time is
    # the same every day. simctl takes a date only in UTC with fractional
    # seconds (2024-01-09T14:41:00.000Z); the local 9:41 is worked out here.
    # The date goes in a call of its own, after the rest: given together with
    # the other flags, the iPad shows the wrong weekday.
    local at
    at=$(TZ=UTC date -j -f %s "$(date -j -f %Y-%m-%dT%H:%M:%S 2024-01-09T09:41:00 +%s)" +%Y-%m-%dT%H:%M:%S.000Z)
    if [[ $type != *Watch* ]]; then
        xcrun simctl status_bar $udid override --dataNetwork wifi --wifiMode active --wifiBars 3 \
            --cellularMode active --cellularBars 4 --operatorName "" --batteryState charged --batteryLevel 100
    fi
    xcrun simctl status_bar $udid override --time "$at" 2>/dev/null || true
    print -n -- $udid
}

# kit_sim_install <udid> <built .app>: a fresh install, so no state is left
# from an earlier run.
kit_sim_install() {
    local udid=$1 app=$2 id
    [[ -d $app ]] || kit_fail "no app at $app: build first, or drop --no-build"
    id=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")
    xcrun simctl terminate $udid $id 2>/dev/null || true
    xcrun simctl uninstall $udid $id 2>/dev/null || true
    xcrun simctl install $udid "$app" || kit_fail "could not install ${app:t}"
}

# kit_sim_data <udid> <bundle id>: the app's data container, to put demo
# documents in before it launches.
kit_sim_data() { xcrun simctl get_app_container $1 $2 data; }

kit_sim_appearance() { xcrun simctl ui $1 appearance $2; }

# kit_sim_shot <udid> <bundle id> <out file> <device type> [-- <launch arguments>]
# Relaunches the app with the arguments, waits for the screen to settle, and
# captures it. Environment variables reach the app when exported with a
# SIMCTL_CHILD_ prefix. The capture goes to capture/; web/ gets it in the
# device's bezel. A landscape capture is framed on its side.
kit_sim_shot() {
    local udid=$1 id=$2 out=$3 type=$4; shift 4
    [[ ${1:-} == -- ]] && shift
    xcrun simctl terminate $udid $id 2>/dev/null || true
    xcrun simctl launch $udid $id "$@" >/dev/null || kit_fail "could not launch $id"
    KIT_UDID=$udid
    kit_settle "$KIT_OUT/capture/$out" _kit_sim_capture
    kit_frame "$KIT_OUT/capture/$out" "$type" "$KIT_OUT/web/$out"
}

_kit_sim_capture() { xcrun simctl io $KIT_UDID screenshot --type=png "$1" >/dev/null 2>&1; }

# kit_frame <screenshot> <device type> <out>: the device's own bezel from
# Xcode, on a transparent surround. Falls back to the bare screenshot, with a
# warning, for a device whose chrome frame-device.swift cannot draw.
kit_frame() {
    local size=(${(s:x:)$(magick "$1" -format '%wx%h' info: 2>/dev/null)})
    if (( size[1] > size[2] )); then
        # On its side: framed upright, then turned back.
        magick "$1" -rotate 90 "$KIT_WORK/upright.png" \
            && "$KIT_WORK/bin/frame-device" "$KIT_WORK/upright.png" "$2" "$KIT_WORK/framed.png" 2>"$KIT_WORK/frame.log" \
            && magick "$KIT_WORK/framed.png" -rotate -90 "$3" && return
    else
        "$KIT_WORK/bin/frame-device" "$1" "$2" "$3" 2>"$KIT_WORK/frame.log" && return
    fi
    kit_warn "no bezel for ${1:t} ($(<"$KIT_WORK/frame.log")); the web copy is the bare screen"
    cp "$1" "$3"
}

# --- Into the README -------------------------------------------------------------

# kit_finish: lists what was made and, with --install, puts it in docs/screenshots.
kit_finish() {
    kit_step "Done: $KIT_OUT"
    ls -1 "$KIT_OUT/web"
    [[ -n $KIT_INSTALL ]] && kit_install
    return 0
}

# Converts each web image to AVIF in docs/screenshots/, at the quality the
# website has always used. An image whose picture matches the one already
# there (within what AVIF and anti-aliasing change) is left alone, so a run
# with nothing new changes nothing in the repository.
kit_install() {
    local dest=docs/screenshots file name changed=0 kept=0
    mkdir -p "$dest"
    for file in "$KIT_OUT"/web/*.png; do
        name=${file:t:r}
        if [[ -f $dest/$name.avif ]] && kit_same_picture "$file" "$dest/$name.avif"; then
            (( ++kept ))
            continue
        fi
        magick "$file" -quality 85 "$dest/.$name.tmp.avif" 2>/dev/null && mv "$dest/.$name.tmp.avif" "$dest/$name.avif" \
            || kit_fail "could not convert $name"
        (( ++changed ))
    done
    kit_step "docs/screenshots: $changed new or changed, $kept unchanged"
}

# kit_same_picture <a> <b>: true when under 0.5% of pixels differ by more than 6%.
kit_same_picture() {
    local size=$(magick "$1" -format '%[fx:w]x%[fx:h]' info: 2>/dev/null)
    [[ $size == $(magick "$2" -format '%[fx:w]x%[fx:h]' info: 2>/dev/null) ]] || return 1
    local differing=$(magick compare -metric AE -fuzz 6% "$1" "$2" null: 2>&1 | grep -oE '^[0-9.e+]+' | head -1)
    local total=$(magick "$1" -format '%[fx:w*h]' info: 2>/dev/null)
    (( ${differing:-$total} < total * 0.005 ))
}
