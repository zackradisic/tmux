#!/bin/bash
# Sign an unsigned iphoneos Tmux2.app (built on homemac with CODE_SIGNING_ALLOWED=NO) on this
# laptop, with this laptop's development identity and the provisioning profile that Xcode put in
# the last local device build. Nothing leaves the keychain; nothing is copied between machines.
#
#   ios/remote-sign.sh <Tmux2.app>
#
# TMUX2_SIGN_ID   identity (hash or name); default: the first "Apple Development" identity
# TMUX2_PROFILE   .mobileprovision; default: the one embedded in $TMUX2_REF_APP
# TMUX2_REF_APP   the last local device build (dev.sh duo), source of profile and entitlements
set -euo pipefail
app=${1:?usage: remote-sign.sh <Tmux2.app>}
team=${TMUX2_TEAM:-469ZHHB7ZW}
bundle=${TMUX2_BUNDLE:-com.zackradisic.tmux2}
ref=${TMUX2_REF_APP:-/tmp/z3ios/dddev/Build/Products/Debug-iphoneos/Tmux2.app}
profile=${TMUX2_PROFILE:-$ref/embedded.mobileprovision}
id=${TMUX2_SIGN_ID:-$(security find-identity -v -p codesigning |
    awk '/Apple Development/ {print $2; exit}')}
[ -n "$id" ] || { echo "no Apple Development identity in the keychain" >&2; exit 1; }
[ -f "$profile" ] || { echo "no provisioning profile at $profile (run ios/dev.sh duo once)" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The profile must cover this app id and still be valid.
security cms -D -i "$profile" >"$work/profile.plist" 2>/dev/null
appid=$(plutil -extract Entitlements.application-identifier raw -o - "$work/profile.plist")
case "$team.$bundle" in
$appid) ;;
*) echo "profile is for $appid, not $team.$bundle" >&2; exit 1 ;;
esac
expires=$(plutil -extract ExpirationDate raw -o - "$work/profile.plist")
[[ "$expires" > "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]] ||
    { echo "profile expired $expires: run ios/dev.sh duo once to renew it" >&2; exit 1; }

# Entitlements: exactly what Xcode signed the last local build with, else the minimal set.
if codesign -d --entitlements - --xml "$ref" >"$work/ent.plist" 2>/dev/null && [ -s "$work/ent.plist" ]; then
    :
else
    cat >"$work/ent.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>$team.$bundle</string>
<key>com.apple.developer.team-identifier</key><string>$team</string>
<key>get-task-allow</key><true/>
</dict></plist>
EOF
fi

cp "$profile" "$app/embedded.mobileprovision"
sign() { codesign --force --sign "$id" --timestamp=none --generate-entitlement-der "$@"; }

# Inside out: nested code first (debug dylibs, frameworks, extensions), the app last.
shopt -s nullglob
for f in "$app"/*.dylib "$app"/Frameworks/*.dylib "$app"/Frameworks/*.framework; do sign "$f"; done
for x in "$app"/PlugIns/*.appex; do
    echo "warning: $x signed without its own entitlements" >&2; sign "$x"
done
sign --entitlements "$work/ent.plist" "$app"
codesign --verify --deep --strict "$app"
echo "signed $(basename "$app") as $(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
