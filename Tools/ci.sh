#!/bin/zsh
# Local CI: FlickCore tests, project generation, and a Debug build of every target.
# Offline; nothing is downloaded. Usage: Tools/ci.sh   (from the repository root)
set -u
cd "$(dirname "$0")/.."
mkdir -p build
DD=build/dd
failed=0

step() { printf "%-28s" "$1"; }
ok()   { echo "ok ${1:-}"; }
bad()  { echo "FAILED (see $1)"; failed=1; }

step "FlickCore tests"
if swift test --package-path Packages/FlickCore > build/core-test.log 2>&1; then
  ok "($(grep -Eo 'with [0-9]+ tests in [0-9]+ suites' build/core-test.log | tail -1))"
else
  bad build/core-test.log
fi

step "Windows core"
if [[ -x .dotnet/sdk/dotnet ]]; then
  # Warnings fail the .NET build (windows/Directory.Build.props). The vector check must pass every
  # vector, and the unit tests must all pass.
  if Tools/dotnet.sh build windows/Flickit.slnx -c Release > build/windows-core.log 2>&1 \
    && Tools/dotnet.sh run --project windows/Flickit.VectorCheck -c Release --no-build -- Docs/test-vectors/protocol-v1.json \
      >> build/windows-core.log 2>&1 \
    && Tools/dotnet.sh run --project windows/Flickit.Core.Tests -c Release --no-build >> build/windows-core.log 2>&1; then
    ok "($(grep -E 'checks,' build/windows-core.log | tail -1); $(tail -1 build/windows-core.log))"
  else
    bad build/windows-core.log
  fi
else
  echo "skipped (no .NET SDK in .dotnet; see Docs/WINDOWS.md, W1)"
fi

step "xcodegen"
xcodegen generate > build/xcodegen.log 2>&1 && ok || bad build/xcodegen.log

for scheme in FlickitMac flick-send; do
  step "build $scheme"
  xcodebuild -project Flick-it.xcodeproj -scheme "$scheme" -configuration Debug -derivedDataPath "$DD" build \
    > "build/$scheme.log" 2>&1 && ok || bad "build/$scheme.log"
done

step "Swift to .NET end to end"
if [[ -x .dotnet/sdk/dotnet && -x "$DD/Build/Products/Debug/flick-send" ]]; then
  # flick-send pairs with and sends to the .NET headless receiver over loopback (W2a).
  SKIP_BUILD=1 Tools/e2e-dotnet.sh > build/e2e-dotnet.log 2>&1 && ok "($(tail -1 build/e2e-dotnet.log | sed 's/^== //'))" \
    || bad build/e2e-dotnet.log
else
  echo "skipped (needs the .NET SDK and the flick-send build)"
fi

step "build FlickitiOS + Share"
xcodebuild -project Flick-it.xcodeproj -scheme FlickitiOS -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD" build \
  > build/FlickitiOS.log 2>&1 && ok || bad build/FlickitiOS.log

step "Share sheet rule"
swift Tools/check-share-rule.swift "$DD/Build/Products/Debug-iphonesimulator/FlickitiOS.app/PlugIns/FlickitShare.appex/Info.plist" \
  > build/share-rule.log 2>&1 && ok "($(tail -1 build/share-rule.log))" || bad build/share-rule.log

step "Release build (Mac)"
xcodebuild -project Flick-it.xcodeproj -scheme FlickitMac -configuration Release -derivedDataPath "$DD" build \
  > build/FlickitMac-release.log 2>&1 && ok || bad build/FlickitMac-release.log

step "Release has no test hook"
if strings "$DD/Build/Products/Release/Flick-it.app/Contents/MacOS/Flick-it" 2>/dev/null | grep -q "FlickitTestAutoPair"; then
  bad "the Release binary"
else
  ok
fi
# Remove the Release copy: macOS grants Local Network access per app binary, and a second copy
# with the same bundle ID can capture the grant meant for the Debug app you run (D18).
rm -rf "$DD/Build/Products/Release/Flick-it.app"

warnings=$(cat build/FlickitMac.log build/flick-send.log build/FlickitiOS.log 2>/dev/null | grep -E "^/.*warning:" | sort -u | wc -l | tr -d ' ')
echo "compiler warnings:          $warnings"
exit $failed
