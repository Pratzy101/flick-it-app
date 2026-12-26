#!/bin/zsh
# Packages the Mac receiver as a .dmg (app + an Applications shortcut) in build/dist.
# Local only: nothing is uploaded, signed with a certificate you don't already have, or notarized.
# Usage: Tools/package-mac.sh   (from the repository root)
#
# It builds Release into its own folder (build/release-dd), so it never touches the Debug app you
# run while developing (D18: two copies with one bundle ID can capture each other's Local Network
# grant). The Release copy is removed after packaging for the same reason; the .dmg keeps it.
set -eu
cd "${0:A:h}/.."
mkdir -p build build/dist

DD=build/release-dd
APP=$DD/Build/Products/Release/Flick-it.app

echo "xcodegen..."
xcodegen generate > build/xcodegen.log 2>&1 || { echo "xcodegen failed (see build/xcodegen.log)"; exit 1; }

echo "Release build..."
xcodebuild -project Flick-it.xcodeproj -scheme FlickitMac -configuration Release \
  -derivedDataPath $DD build > build/package-mac.log 2>&1 \
  || { echo "Build failed (see build/package-mac.log)"; exit 1; }

# Release must not carry the Debug-only pairing hook (same check as Tools/ci.sh).
if strings "$APP/Contents/MacOS/Flick-it" | grep -q "FlickitTestAutoPair"; then
  echo "Refusing to package: the Release binary contains the test hook."
  exit 1
fi
codesign --verify --deep --strict "$APP" || { echo "Signature check failed."; exit 1; }

version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")
dmg=build/dist/Flick-it-$version-$build.dmg

stage=$(mktemp -d build/dist/stage.XXXXXX)
trap 'rm -rf "$stage"' EXIT
cp -R "$APP" "$stage/"
ln -s /Applications "$stage/Applications"
rm -f "$dmg"
hdiutil create -volname "Flick-it" -srcfolder "$stage" -format UDZO -ov "$dmg" > /dev/null
rm -rf "$APP"

echo "Built $dmg"
shasum -a 256 "$dmg"
echo "Signature:"
codesign -dv "$stage/Flick-it.app" 2>&1 | grep -E "Authority|Signature|TeamIdentifier" | sed 's/^/  /'
echo
echo "Not notarized. On another Mac, Gatekeeper blocks the first launch: right-click the app,"
echo "Open, then Open again. A free Apple ID can't notarize."
