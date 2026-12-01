#!/bin/bash
# Build the graph's static library for one Xcode platform:
#   graphcore/build.sh mac|ios|sim
# Xcode links target/<triple>/release/libgraphcore.a (LIBRARY_SEARCH_PATHS
# per SDK in the project; include/module.modulemap autolinks it).
set -euo pipefail
cd "$(dirname "$0")"
case ${1:-mac} in
mac) triple=aarch64-apple-darwin ;;
ios) triple=aarch64-apple-ios ;;
sim) triple=aarch64-apple-ios-sim ;;
*) echo "usage: graphcore/build.sh mac|ios|sim" >&2; exit 2 ;;
esac
# The app's deployment targets, so the linker does not warn per object.
export IPHONEOS_DEPLOYMENT_TARGET=26.0 MACOSX_DEPLOYMENT_TARGET=26.0
log=$(mktemp)
status=0
cargo build --release --quiet --target "$triple" >"$log" 2>&1 || status=$?
[ $status = 0 ] || grep -vE '^warning' "$log" | grep -E -A3 '^error' | head -40 >&2
rm -f "$log"
exit $status
