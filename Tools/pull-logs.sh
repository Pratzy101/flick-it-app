#!/bin/zsh
# Collects Flick-it's logs into build/diag: the iPhone app's and Share Extension's debug files,
# and the Mac's unified log. Usage: Tools/pull-logs.sh <iPhone UDID> [hours of Mac log, default 2]
# The bundle prefix comes from Config/Local.xcconfig.
cd "${0:A:h}/.." || exit 1
udid=${1:?usage: Tools/pull-logs.sh <iPhone UDID> [hours]}
hours=${2:-2}
prefix=$(sed -n 's/^FLICKIT_BUNDLE_PREFIX *= *//p' Config/Local.xcconfig)
prefix=${prefix:-com.example.flickit}
out=build/diag
mkdir -p $out

for target in ios ios.share; do
    xcrun devicectl device copy from --device $udid \
        --domain-type appDataContainer --domain-identifier $prefix.$target \
        --source "Library/Application Support/flickit-debug.log" \
        --destination $out/$target.log >/dev/null 2>&1 \
        && echo "$out/$target.log" || echo "no debug log yet for $prefix.$target"
done
/usr/bin/log show --last ${hours}h --info --style compact \
    --predicate 'subsystem CONTAINS "flickit"' > $out/mac.log && echo "$out/mac.log"
