#!/bin/zsh
# Copies Motion Lab recordings off the iPhone into the FlickCore test fixtures, then runs the
# detector against them. Recordings come from Settings › Developer › Motion Lab (Debug builds).
#
# Usage: FLICKIT_PHONE=<UDID> Tools/motion-pull.sh     (UDID from: xcrun devicectl list devices)
set -eu
cd "$(dirname "$0")/.."
PHONE=${FLICKIT_PHONE:?set FLICKIT_PHONE to the iPhone UDID from 'xcrun devicectl list devices'}
DEST=Packages/FlickCore/Tests/FlickCoreTests/Fixtures/motion
# The iPhone app's bundle ID comes from your FLICKIT_BUNDLE_PREFIX (Config/Local.xcconfig).
PREFIX=$(sed -n 's/^FLICKIT_BUNDLE_PREFIX *= *//p' Config/Local.xcconfig 2>/dev/null | tail -1)
PREFIX=${PREFIX:-com.example.flickit}
mkdir -p "$DEST"

xcrun devicectl device copy from --device "$PHONE" \
  --domain-type appDataContainer --domain-identifier "$PREFIX.ios" \
  --source Documents/MotionLab --destination "$DEST" > /dev/null
echo "recordings:"
find "$DEST" -name "*.csv" | sed 's#.*/#  #'

# Swift Testing filters on the type name; the suite's display name matched nothing before.
swift test --package-path Packages/FlickCore --filter RecordedFlickTests 2>&1 \
  | sed -E 's/\x1b\[[0-9;]*m//g' | grep -E "detected|Test run with|recorded|passed after|failed after"
