#!/bin/bash
# Build the app, run it in the simulator against this Mac's real tmux2
# server, and take a screenshot. See .claude/skills/ios-sim-test/SKILL.md.
#
#   ios/test-sim.sh <shot.png> [agent-id-substring] [DEBUG_ENV=value ...]
set -euo pipefail

shot=$1
open=${2:-}
shift $(( $# < 2 ? $# : 2 ))

sim=${TMUX2_IOS_SIM:-'iPhone 17 Pro'}
bundle=com.morphllm.tmux2
derived=${TMUX2_IOS_DERIVED:-/tmp/t2ios/dd}
wait=${TMUX2_IOS_WAIT:-5}
keys=$HOME/.ssh/authorized_keys
host='{"id":"6D49AF53-6415-4BF2-9FB9-94B4609F06FA","name":"mac","address":"127.0.0.1","port":22,"user":"'$USER'","command":"~/.local/bin/tmux2-app ~/Code/tmux2-slack/tmux -L tmux2"}'
seed=$(printf '11%.0s' {1..32})   # only ever authorized from 127.0.0.1, below

cd "$(dirname "$0")"
xcodebuild -project Tmux2.xcodeproj -scheme Tmux2 -destination "platform=iOS Simulator,name=$sim" \
    -derivedDataPath "$derived" CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES \
    DEVELOPMENT_TEAM= build 2>&1 | grep -E 'error:|BUILD (SUCCEEDED|FAILED)'
xcrun simctl boot "$sim" 2>/dev/null || true
xcrun simctl bootstatus "$sim" >/dev/null
xcrun simctl install "$sim" "$derived/Build/Products/Debug-iphonesimulator/Tmux2.app"
xcrun simctl terminate "$sim" $bundle 2>/dev/null || true

launch() {
    env SIMCTL_CHILD_TMUX2_TEST_KEY="$seed" SIMCTL_CHILD_TMUX2_TEST_HOST="$host" "$@" \
        xcrun simctl launch "$sim" $bundle >/dev/null
}

# The debug build writes its public key on launch.
launch
sleep 2
container=$(xcrun simctl get_app_container "$sim" $bundle data)
line="from=\"127.0.0.1\" $(cat "$container/Documents/public-key.txt")"
xcrun simctl terminate "$sim" $bundle

# Only this line goes in and comes out; the phone's key is not touched.
revoke() {
    grep -vF "$line" "$keys" > "$keys.tmux2-test" || true
    cat "$keys.tmux2-test" > "$keys"
    rm -f "$keys.tmux2-test"
}
trap revoke EXIT
echo "$line" >> "$keys"

extra=()
[ -n "$open" ] && extra+=("SIMCTL_CHILD_TMUX2_TEST_OPEN=$open")
for pair in "$@"; do extra+=("SIMCTL_CHILD_$pair"); done
launch ${extra[@]+"${extra[@]}"}
sleep "$wait"
xcrun simctl io "$sim" screenshot "$shot" 2>/dev/null
xcrun simctl terminate "$sim" $bundle
echo "$shot"
