#!/bin/zsh
# Rebuilds Flick-it and reinstalls it on the iPhone. A free Apple ID signs for 7 days, so run this
# at least once a week.
#
# This goes online: -allowProvisioningUpdates talks to Apple and can register App IDs. Nothing runs
# until you say so by setting FLICKIT_ALLOW_ONLINE=1 on the command line, once per run.
#
#   FLICKIT_ALLOW_ONLINE=1 Tools/refresh-iphone.sh <iPhone UDID> [Debug|Release]
#
# Find the UDID with: xcrun devicectl list devices
# The iPhone must be unlocked and reachable (USB, or the same Wi-Fi once paired in Xcode).
# Default is Debug, the configuration that has been tested on the device; Release has not.
set -eu
cd "${0:A:h}/.."

udid=${1:?usage: FLICKIT_ALLOW_ONLINE=1 Tools/refresh-iphone.sh <iPhone UDID> [Debug|Release]}
config=${2:-Debug}
[[ $config == Debug || $config == Release ]] || { echo "Configuration must be Debug or Release."; exit 1; }
[[ ${FLICKIT_ALLOW_ONLINE:-} == 1 ]] || {
  echo "This contacts Apple to refresh provisioning. Re-run with FLICKIT_ALLOW_ONLINE=1 once you've agreed."
  exit 1
}
[[ -f Config/Local.xcconfig ]] || { echo "Missing Config/Local.xcconfig (copy Config/Local.xcconfig.example and set DEVELOPMENT_TEAM)."; exit 1; }

prefix=$(sed -n 's/^FLICKIT_BUNDLE_PREFIX *= *//p' Config/Local.xcconfig)
prefix=${prefix:-com.example.flickit}
DD=build/ios-dd   # its own folder: never rebuilds the Mac app you may be testing against
mkdir -p build

echo "xcodegen..."
xcodegen generate > build/xcodegen.log 2>&1 || { echo "xcodegen failed (see build/xcodegen.log)"; exit 1; }

echo "Building FlickitiOS ($config) for the device..."
xcodebuild -project Flick-it.xcodeproj -scheme FlickitiOS -configuration $config \
  -destination 'generic/platform=iOS' -derivedDataPath $DD -allowProvisioningUpdates build \
  > build/refresh-iphone.log 2>&1 || { echo "Build failed (see build/refresh-iphone.log)"; exit 1; }

app=$DD/Build/Products/$config-iphoneos/FlickitiOS.app
echo "Installing..."
xcrun devicectl device install app --device $udid "$app"
echo "Launching..."
xcrun devicectl device process launch --device $udid $prefix.ios || echo "Installed; open it by hand (phone locked?)."

date +%F > build/last-iphone-refresh
echo "Done. Signing lapses about $(date -v+7d +%F). Run this again before then."
