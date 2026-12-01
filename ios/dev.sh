#!/bin/bash
# The inner loop: an incremental Debug build for one target, installed and
# launched, with the time each step took.
#
#   ios/dev.sh          the iPhone Duo: build, install, launch
#   ios/dev.sh sim      the iPhone simulator (TMUX2_SIM picks another)
#   ios/dev.sh mac      the Mac app, built and copied to ~/Applications/z3.app
#                       (TMUX2_MAC_APP picks another path); never quits or
#                       relaunches a running copy: quit and reopen it by hand
#
# Fast because nothing is redone: one derived-data folder per target that
# is never cleaned, the active architecture only, no dSYM, and no index
# store. Change those and the next build starts from scratch.
set -euo pipefail
cd "$(dirname "$0")"

target=${1:-duo}
device=${TMUX2_DUO:-00008160-000634A801800036}
team=${TMUX2_TEAM:-469ZHHB7ZW}
bundle=${TMUX2_BUNDLE:-com.zackradisic.tmux2}
sim=${TMUX2_SIM:-iPhone 17 Pro}

fast=(ONLY_ACTIVE_ARCH=YES DEBUG_INFORMATION_FORMAT=dwarf COMPILER_INDEX_STORE_ENABLE=NO)
t0=$(date +%s)
step() { local now; now=$(date +%s); printf '%-8s %3ds\n' "$1" $((now - t0)); t0=$now; }

build() {
    local log; log=$(mktemp)
    if ! xcodebuild -project Tmux2.xcodeproj -scheme Tmux2 -configuration Debug "$@" "${fast[@]}" \
        -quiet build >"$log" 2>&1; then
        grep -E "error:" "$log" | sort -u | head -20 || tail -30 "$log"
        rm -f "$log"; exit 1
    fi
    grep -E "error:" "$log" | grep -v "exit code 0" | head -5 || true
    rm -f "$log"
}

# The graph's Rust library (graphcore/), for this target's platform.
rust() { graphcore/build.sh "$1" || exit 1; step rust; }

case $target in
duo)
    rust ios
    dd=/tmp/z3ios/dddev
    build -destination "id=$device" -derivedDataPath $dd -allowProvisioningUpdates \
        DEVELOPMENT_TEAM=$team PRODUCT_BUNDLE_IDENTIFIER=$bundle
    step build
    timeout 180 xcrun devicectl device install app --device "$device" \
        $dd/Build/Products/Debug-iphoneos/Tmux2.app >/dev/null
    step install
    # A locked phone refuses the launch: say so once, do not retry.
    timeout 60 xcrun devicectl device process launch --terminate-existing --device "$device" $bundle \
        >/dev/null 2>&1 || echo "launch refused (phone locked?): installed, open it by hand"
    step launch
    ;;
sim)
    rust sim
    dd=/tmp/t2ios/dd
    build -destination "platform=iOS Simulator,name=$sim" -derivedDataPath $dd \
        CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM=
    step build
    timeout 60 xcrun simctl boot "$sim" 2>/dev/null || true
    timeout 120 xcrun simctl install "$sim" $dd/Build/Products/Debug-iphonesimulator/Tmux2.app
    step install
    # TMUX2_QUIET=1: no notification prompt (it blocks scripted screenshots).
    [ -n "${TMUX2_QUIET:-}" ] && export SIMCTL_CHILD_TMUX2_TEST_NO_NOTIFY=1
    timeout 60 xcrun simctl launch --terminate-running-process "$sim" com.morphllm.tmux2 >/dev/null
    step launch
    ;;
mac)
    rust mac
    build -destination "platform=macOS" -derivedDataPath /tmp/t2ios/mac CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
    step build
    echo "built /tmp/t2ios/mac/Build/Products/Debug/Tmux2.app"
    app=${TMUX2_MAC_APP:-$HOME/Applications/z3.app}
    rm -rf "$app" && cp -R /tmp/t2ios/mac/Build/Products/Debug/Tmux2.app "$app"
    step install
    echo "installed $app (a running copy keeps the old build until reopened)"
    ;;
*)
    echo "usage: ios/dev.sh [duo|sim|mac]" >&2; exit 2
    ;;
esac
