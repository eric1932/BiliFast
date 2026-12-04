#!/bin/bash
# Builds RateProbe, installs it and runs it, its output streamed here (and kept in the app's Documents).
#
#   tools/rate_probe/run.sh sim                        # the booted simulator: logic only, its numbers mean nothing
#   TEAM=<team id> tools/rate_probe/run.sh phone <udid> # an iPhone; it must be unlocked and left alone for the run
#
# Passed on to the app: RP_MODE (auto, default, or manual), RP_TRIALS (comma list, default all: see Trial.all),
# RP_CYCLES (switch pairs per trial, default 3), RP_ROUNDS (default 1), RP_SOURCE (manual: hls or mp4).
# BUNDLE overrides the bundle id (default dev.rateprobe.<team>).
set -euo pipefail
cd "$(dirname "$0")"
target=${1:?sim or phone}
[ -d RateProbe/Media ] || ./make_media.sh

env_json() {
  local first=1
  printf '{'
  for key in RP_MODE RP_TRIALS RP_CYCLES RP_ROUNDS RP_SOURCE; do
    if [ -n "${!key:-}" ]; then
      [ $first -eq 1 ] || printf ','
      printf '"%s":"%s"' "$key" "${!key}"
      first=0
    fi
  done
  printf '}'
}
export RP_MODE=${RP_MODE:-auto}

case "$target" in
  sim)
    device=$(xcrun simctl list devices booted | sed -nE 's/.*\(([0-9A-F-]{36})\) \(Booted\).*/\1/p' | head -1)
    [ -n "$device" ] || { echo "no booted simulator"; exit 1; }
    bundle=${BUNDLE:-dev.rateprobe.app}
    xcodebuild -quiet -project RateProbe.xcodeproj -scheme RateProbe -configuration Debug \
      -destination "id=$device" -derivedDataPath build PRODUCT_BUNDLE_IDENTIFIER="$bundle" \
      CODE_SIGNING_ALLOWED=NO build
    xcrun simctl install "$device" build/Build/Products/Debug-iphonesimulator/RateProbe.app
    for key in RP_MODE RP_TRIALS RP_CYCLES RP_ROUNDS RP_SOURCE; do
      [ -z "${!key:-}" ] || export "SIMCTL_CHILD_$key=${!key}"
    done
    exec xcrun simctl launch --console-pty --terminate-running-process "$device" "$bundle"
    ;;
  phone)
    device=${2:?UDID of the iPhone, from xcrun devicectl list devices}
    team=${TEAM:?TEAM=<development team id>}
    lower=$(echo "$team" | tr '[:upper:]' '[:lower:]')
    bundle=${BUNDLE:-dev.rateprobe.$lower}
    xcodebuild -quiet -project RateProbe.xcodeproj -scheme RateProbe -configuration Release \
      -destination "id=$device" -derivedDataPath build -allowProvisioningUpdates \
      -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team" PRODUCT_BUNDLE_IDENTIFIER="$bundle" build
    xcrun devicectl device install app --device "$device" build/Build/Products/Release-iphoneos/RateProbe.app \
      > /dev/null
    exec xcrun devicectl device process launch --device "$device" --terminate-existing --console \
      --environment-variables "$(env_json)" "$bundle"
    ;;
  *)
    echo "sim or phone"
    exit 1
    ;;
esac
