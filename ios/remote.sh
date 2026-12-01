#!/bin/bash
# Build on homemac instead of this laptop. See REMOTE-BUILD.md.
#
#   ios/remote.sh sim            sync, build for the simulator on homemac, boot it there, install, launch
#   ios/remote.sh shot <name>    screenshot that simulator -> /tmp/z3remote/<name>.png on this laptop
#   ios/remote.sh mac            sync, build the Mac app on homemac (never launched)
#   ios/remote.sh duo            sync, build iphoneos unsigned on homemac, copy back, sign here,
#                                install + launch on the Duo from this laptop
#   ios/remote.sh fake [stop]    start (or stop) the fake agenthubd on homemac
#   ios/remote.sh sync | down    sync only | shut the homemac simulator down
#
# Any TMUX2_TEST_* in the environment reaches the simulator app (as SIMCTL_CHILD_TMUX2_TEST_*).
# TMUX2_NO_INSTALL=1 stops `duo` after signing.
# TMUX2_REMOTE_SRC=<dir> ships that ios/ folder instead of this one; TMUX2_REMOTE=<ssh host>.
# TMUX2_FAKE=1 points the simulator app at the fake daemon (starts it if needed).
# Nothing here runs xcodebuild or a simulator on the laptop; `duo` runs only codesign + devicectl.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=${TMUX2_REMOTE_SRC:-$here}     # the ios/ folder to ship (another worktree's, a scratch copy)

host=${TMUX2_REMOTE:-homemac}
rdir=Code/tmux2-ios/ios            # relative to the remote home
rbase=Code/tmux2-ios/remote        # helpers: bin/timeout shim, fake daemon, outside the synced tree
sim=${TMUX2_SIM:-iPhone 17 Pro}
out=/tmp/z3remote
device=${TMUX2_DUO:-00008160-000634A801800036}
team=${TMUX2_TEAM:-469ZHHB7ZW}
bundle=${TMUX2_BUNDLE:-com.zackradisic.tmux2}
fakesock=/tmp/t2remote/fake.sock

t0=$(date +%s)
step() { local now; now=$(date +%s); printf '%-8s %3ds\n' "$1" $((now - t0)); t0=$now; }

# One shared ssh connection for the run's calls (kept 2 min): sync, build and copy-back skip the
# handshake. Command-line options only; ~/.ssh/config is not touched.
sshopts=(-o BatchMode=yes -o ControlMaster=auto -o "ControlPath=/tmp/z3remote-ssh-%r@%h:%p" -o ControlPersist=120)

# The remote shell: cargo on PATH, and a `timeout` (macOS has none; dev.sh uses it).
remote() {
    ssh "${sshopts[@]}" "$host" "export PATH=\$HOME/$rbase/bin:\$HOME/.cargo/bin:\$PATH; $*"
}

setup() {
    remote "mkdir -p $rdir $rbase/bin; test -x $rbase/bin/timeout || {
        printf '%s\n' '#!/usr/bin/perl' '# timeout SECS CMD...: SIGALRM after SECS (survives exec)' \
            'my \$s = shift; \$s =~ s/s\$//; alarm \$s; exec @ARGV or die \"exec \$ARGV[0]: \$!\\n\";' \
            > $rbase/bin/timeout; chmod +x $rbase/bin/timeout; }"
}

sync() {
    setup
    # --delete stays inside ios/: only files under the synced folder are removed over there.
    rsync -a --delete -e "ssh ${sshopts[*]}" \
        --exclude 'graphcore/target/' --exclude '.build/' --exclude 'DerivedData/' \
        --exclude 'xcuserdata/' --exclude '*.xcuserstate' --exclude '.DS_Store' \
        "$src/" "$host:$rdir/"
    step sync
}

# TMUX2_TEST_* from here, as exports for the far side (quoted for the remote shell).
testenv() {
    local e v
    while IFS= read -r e; do
        v=${!e}
        printf 'export SIMCTL_CHILD_%s=%q; ' "$e" "$v"
    done < <(compgen -e | grep '^TMUX2_TEST_' || true)
    if [ -n "${TMUX2_FAKE:-}" ]; then
        local fakehost='{"id":"6D49AF53-6415-4BF2-9FB9-94B4609F0FAE","name":"fake","address":"fake","port":22,"user":"fake","kind":"agenthub","command":"fake"}'
        printf 'export SIMCTL_CHILD_TMUX2_TEST_HOST=%q SIMCTL_CHILD_TMUX2_TEST_DAEMON_SOCK=%q; ' \
            "$fakehost" "$fakesock"
    fi
    [ -n "${TMUX2_QUIET:-}" ] && printf 'export TMUX2_QUIET=1; '
    true
}

fake() {
    case ${1:-start} in
    start)
        remote "mkdir -p /tmp/t2remote; cd $rbase
            if [ -f fake.pid ] && kill -0 \$(cat fake.pid) 2>/dev/null; then echo 'fake daemon already running'; exit 0; fi
            rm -f $fakesock
            AGENTHUB_SOCK=$fakesock nohup python3 -I fake_agenthubd.py >fake.log 2>&1 </dev/null &
            echo \$! > fake.pid
            for i in 1 2 3 4 5 6 7 8 9 10; do [ -S $fakesock ] && break; sleep 0.3; done
            [ -S $fakesock ] && echo 'fake daemon on $fakesock' || { echo 'fake daemon did not start:'; tail fake.log; exit 1; }"
        ;;
    stop)
        remote "cd $rbase; [ -f fake.pid ] && kill \$(cat fake.pid) 2>/dev/null; rm -f fake.pid $fakesock; echo stopped"
        ;;
    esac
}

target=${1:-}
case $target in
sync) sync ;;
sim)
    [ -n "${TMUX2_FAKE:-}" ] && fake start
    sync
    remote "$(testenv) export TMUX2_SIM=$(printf %q "$sim"); cd $rdir && ./dev.sh sim"
    step total
    ;;
mac)
    sync
    remote "cd $rdir && ./dev.sh mac"
    ;;
shot)
    name=${2:?usage: remote.sh shot <name>}
    mkdir -p "$out"
    remote "mkdir -p /tmp/z3remote && timeout 30 xcrun simctl io $(printf %q "$sim") screenshot /tmp/z3remote/$name.png >/dev/null 2>&1"
    scp -q "${sshopts[@]}" "$host:/tmp/z3remote/$name.png" "$out/$name.png"
    echo "$out/$name.png"
    ;;
fake) fake "${2:-start}" ;;
down)
    remote "timeout 60 xcrun simctl shutdown $(printf %q "$sim") 2>&1 || true"
    ;;
duo)
    # A phone build made with an older Xcode than the laptop's loses the foldable (Duo) layout.
    lv=$(xcodebuild -version | head -1); rv=$(ssh -o BatchMode=yes "${TMUX2_REMOTE:-homemac}" 'xcodebuild -version | head -1')
    if [ "$lv" != "$rv" ] && [ -z "${TMUX2_ALLOW_SDK_MISMATCH:-}" ]; then
        echo "refusing: homemac has $rv, laptop has $lv; a phone build from it drops the Duo layout. Use ios/dev.sh." >&2; exit 3
    fi
    sync
    # Unsigned device build over there: no identity is needed on homemac.
    remote "cd $rdir && graphcore/build.sh ios && log=\$(mktemp) && \
        if ! xcodebuild -project Tmux2.xcodeproj -scheme Tmux2 -configuration Debug \
            -destination generic/platform=iOS -derivedDataPath /tmp/z3ios/ddremote \
            ONLY_ACTIVE_ARCH=YES DEBUG_INFORMATION_FORMAT=dwarf COMPILER_INDEX_STORE_ENABLE=NO \
            CODE_SIGNING_ALLOWED=NO DEVELOPMENT_TEAM=$team PRODUCT_BUNDLE_IDENTIFIER=$bundle \
            -quiet build >\$log 2>&1; then grep -E 'error:' \$log | sort -u | head -20 || tail -30 \$log; exit 1; fi; rm -f \$log"
    step build
    mkdir -p "$out/duo"
    rsync -a --delete -e "ssh ${sshopts[*]}" "$host:/tmp/z3ios/ddremote/Build/Products/Debug-iphoneos/Tmux2.app/" "$out/duo/Tmux2.app/"
    step copy
    "$here/remote-sign.sh" "$out/duo/Tmux2.app"
    step sign
    [ -n "${TMUX2_NO_INSTALL:-}" ] && { echo "signed: $out/duo/Tmux2.app (not installed)"; exit 0; }
    if pgrep -fl 'devicectl device install' >/dev/null; then
        echo "another devicectl install is running: signed app left at $out/duo/Tmux2.app"; exit 0
    fi
    timeout 180 xcrun devicectl device install app --device "$device" "$out/duo/Tmux2.app" >/dev/null
    step install
    timeout 60 xcrun devicectl device process launch --terminate-existing --device "$device" "$bundle" \
        >/dev/null 2>&1 || echo "launch refused (phone locked?): installed, open it by hand"
    step launch
    ;;
*)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2
    ;;
esac
