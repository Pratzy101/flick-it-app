#!/bin/zsh
# End-to-end check of the Mac receiver using the flick-send CLI.
# Builds a Debug Mac app, launches it in test mode (auto-confirms pairing; Debug builds only),
# pairs the CLI, sends a photo, a PDF and a link, then reports what landed.
# Usage: Tools/e2e-mac.sh   (run from the repository root)
set -u
cd "$(dirname "$0")/.."

DD=build/dd
APP="$DD/Build/Products/Debug/Flick-it.app"
CLI="$DD/Build/Products/Debug/flick-send"
STATE=build/cli-state
PHOTO="/System/Library/Desktop Pictures/Mac Blue.heic"
PDF="/System/Library/Audio/MIDI Devices/Generic/Images/Keyboard.pdf"
LINK="https://example.com/flick-it-e2e"

echo "== build"
xcodegen generate > build/xcodegen.log 2>&1 || { echo "xcodegen failed"; exit 1; }
for scheme in FlickitMac flick-send; do
  xcodebuild -project Flick-it.xcodeproj -scheme "$scheme" -configuration Debug -derivedDataPath "$DD" build > "build/$scheme.log" 2>&1 \
    || { echo "$scheme build failed (see build/$scheme.log)"; exit 1; }
done

echo "== launch Mac app in test mode"
pkill -x Flick-it 2>/dev/null; sleep 1
open "$APP" --args -FlickitTestAutoPair YES
sleep 4
STARTED=$(date "+%Y-%m-%d %H:%M:%S")

echo "== discover"
"$CLI" list --state "$STATE"

echo "== pair (the CLI keeps one identity in $STATE, so re-pairing replaces the Mac's entry, never adds one)"
# Always pair: the Mac may have forgotten the CLI even if the CLI still lists the Mac.
"$CLI" pair --yes --state "$STATE" --name "E2E CLI" || exit 1

echo "== send photo, PDF, link (one flick each)"
"$CLI" send "$PHOTO" --state "$STATE" --x 0.30 --y 0.30 || exit 1
"$CLI" send "$PDF"   --state "$STATE" --x 0.70 --y 0.40 || exit 1
"$CLI" send "$LINK"  --state "$STATE" --x 0.50 --y 0.65 || exit 1

echo "== send a batch in ONE flick: photo + PDF + text (lands as a fanned stack)"
"$CLI" send "$PHOTO" "$PDF" --text "Flicked from the e2e script" --state "$STATE" --x 0.40 --y 0.45 || exit 1

echo "== verify digests"
for f in "$PHOTO" "$PDF"; do
  name=$(basename "$f")
  got=$(ls -t ~/Downloads/Flick-it | grep -F "${name%.*}" | head -1)
  if [[ -n "$got" ]] && [[ "$(shasum -a 256 < "$f")" == "$(shasum -a 256 < ~/Downloads/Flick-it/$got)" ]]; then
    echo "OK   $name -> ~/Downloads/Flick-it/$got (SHA-256 matches)"
  else
    echo "FAIL $name"
  fi
done

echo "== receiver log"
sleep 1
log show --last 3m --predicate 'subsystem == "flickit"' --style compact 2>/dev/null | grep -E "Landed|Paired|TEST MODE|failed" | sed -E 's/^.*Receiver\] //'
echo "== back to normal mode (test mode auto-confirms pairing for anyone on the network)"
pkill -x Flick-it 2>/dev/null; sleep 1
open "$APP"
echo "== done"
