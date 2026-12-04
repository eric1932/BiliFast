#!/bin/bash
# Signs an unsigned BiliFast IPA (test-ipa.yml's artifact) for a development install with a personal team's
# provisioning profile, under that profile's bundle id, and installs it. As scripts/mac.py's phone build: the profile
# goes in as embedded.mobileprovision, the entitlements are the profile's without keychain-access-groups, the
# frameworks are signed before the app. The original app's communication-notification entitlement is dropped (a free
# team has none), so those notifications won't come.
#
#   tools/rate_probe/sign_test_ipa.sh <unsigned.ipa> <profile.mobileprovision> <device udid> [home screen name]
set -euo pipefail
ipa=${1:?unsigned IPA}
profile=${2:?provisioning profile}
device=${3:?device UDID}
name=${4:-BiliFast测试}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

unzip -q "$ipa" -d "$work"
app="$work/Payload/Runner.app"
[ -d "$app" ] || { echo "no Payload/Runner.app in $ipa"; exit 1; }

security cms -D -i "$profile" > "$work/profile.plist"
plutil -extract Entitlements xml1 -o "$work/entitlements.plist" "$work/profile.plist"
plutil -remove keychain-access-groups "$work/entitlements.plist" 2>/dev/null || true
appid=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:application-identifier" "$work/profile.plist")
team=$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.team-identifier" "$work/profile.plist")
bundle=${appid#"$team".}

# The signing identity whose certificate the profile names.
identity=$(python3 -I - "$work/profile.plist" <<'EOF'
import hashlib, plistlib, subprocess, sys
certs = plistlib.load(open(sys.argv[1], "rb"))["DeveloperCertificates"]
wanted = {hashlib.sha1(c).hexdigest().upper() for c in certs}
listing = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
for line in listing.splitlines():
    parts = line.split()
    if len(parts) > 1 and parts[1] in wanted:
        print(parts[1])
        break
EOF
)
[ -n "$identity" ] || { echo "no signing identity in the keychain matches the profile's certificate"; exit 1; }

/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle" "$app/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleDisplayName" "$app/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $name" "$app/Info.plist"
rm -rf "$app/_CodeSignature"
cp "$profile" "$app/embedded.mobileprovision"

for item in "$app"/Frameworks/*; do
  codesign -f -s "$identity" "$item" > /dev/null
done
codesign -f -s "$identity" --entitlements "$work/entitlements.plist" "$app" > /dev/null
codesign --verify --strict "$app"
echo "signed $bundle ($name) for team $team"

xcrun devicectl device install app --device "$device" "$app" > /dev/null
echo "installed on $device"
