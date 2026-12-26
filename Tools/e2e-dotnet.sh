#!/bin/zsh
# Swift-to-.NET interop, end to end over loopback (Docs/WINDOWS.md, W2a): the real flick-send CLI
# pairs with and sends to the .NET headless receiver, then every file is checked by SHA-256.
# Everything stays on this Mac: the receiver listens on 127.0.0.1 only, and both sides keep their
# keys in build/e2e-dotnet, never in the Keychain or the real flick-send state.
# Usage: Tools/e2e-dotnet.sh   (from the repository root; SKIP_BUILD=1 reuses existing builds)
set -u
cd "$(dirname "$0")/.."

DD=build/dd
CLI="$DD/Build/Products/Debug/flick-send"
RX=windows/Flickit.Headless/bin/Release/net11.0/flickit-headless.dll
WORK=build/e2e-dotnet
PORT=${E2E_PORT:-18765}
PHOTO="/System/Library/Desktop Pictures/Mac Blue.heic"
PDF="/System/Library/Audio/MIDI Devices/Generic/Images/Keyboard.pdf"
LINK="https://example.com/flick-it-e2e-dotnet"
TEXT="Flicked from the .NET e2e script"
passed=0
failed=0
pass() { echo "PASS $1"; passed=$((passed + 1)); }
fail() { echo "FAIL $1"; failed=$((failed + 1)); }

if [[ -z ${SKIP_BUILD:-} ]]; then
  echo "== build"
  mkdir -p build
  xcodegen generate > build/xcodegen.log 2>&1 || { echo "xcodegen failed"; exit 1; }
  xcodebuild -project Flick-it.xcodeproj -scheme flick-send -configuration Debug -derivedDataPath "$DD" build \
    > build/flick-send.log 2>&1 || { echo "flick-send build failed (see build/flick-send.log)"; exit 1; }
  Tools/dotnet.sh build windows/Flickit.slnx -c Release > build/windows-core.log 2>&1 \
    || { echo ".NET build failed (see build/windows-core.log)"; exit 1; }
fi

rm -rf "$WORK"
mkdir -p "$WORK/sources"
head -c 20000000 /dev/urandom > "$WORK/sources/big.bin"       # 77 chunks, acks every 4 MiB
: > "$WORK/sources/empty.txt"                                   # zero bytes
print -r -- "reserved name on Windows" > "$WORK/sources/CON.txt" # must land as _CON.txt

echo "== start the .NET receiver on 127.0.0.1:$PORT"
Tools/dotnet.sh "$RX" --data "$WORK/receiver" --port "$PORT" --pair 300 --accept-pairing --name "E2E .NET" \
  > "$WORK/receiver.log" 2>&1 &
RXPID=$!
trap 'kill $RXPID 2>/dev/null; wait $RXPID 2>/dev/null' EXIT
for _ in {1..100}; do
  grep -q "^listening" "$WORK/receiver.log" 2>/dev/null && break
  sleep 0.2
done
grep "^listening" "$WORK/receiver.log" || { echo "receiver didn't start:"; cat "$WORK/receiver.log"; exit 1; }
TO=(--host 127.0.0.1 --port "$PORT" --state "$WORK/cli")

echo "== pair"
if "$CLI" pair --yes "${TO[@]}" --name "E2E CLI"; then pass "pair"; else fail "pair"; fi

echo "== send: photo, PDF, link, a batch with text, 20 MB, an empty file, a reserved name"
for item in "$PHOTO" "$PDF" "$LINK" "$WORK/sources/big.bin" "$WORK/sources/empty.txt" "$WORK/sources/CON.txt"; do
  if "$CLI" send "$item" "${TO[@]}" --x 0.25 --y 0.75 > "$WORK/send.log" 2>&1; then pass "send $(basename "$item")"
  else fail "send $(basename "$item")"; cat "$WORK/send.log"; fi
done
if "$CLI" send "$PHOTO" "$PDF" --text "$TEXT" "${TO[@]}" > "$WORK/send.log" 2>&1; then pass "batch of three in one flick"
else fail "batch of three in one flick"; cat "$WORK/send.log"; fi

echo "== a stranger that has the receiver pinned but another identity is refused"
mkdir -p "$WORK/stranger"
cp "$WORK/cli/trusted-peers.json" "$WORK/stranger/"
if "$CLI" send "$PDF" --host 127.0.0.1 --port "$PORT" --state "$WORK/stranger" > "$WORK/stranger.log" 2>&1; then
  fail "stranger refused (it was accepted)"
else
  sleep 0.5
  grep -q "sent notPaired" "$WORK/receiver.log" && pass "stranger refused with notPaired" || fail "stranger refused with notPaired"
fi

echo "== verify what landed"
RECEIVED="$WORK/receiver/Received"
digest() { shasum -a 256 < "$1" | cut -d' ' -f1; }
for source in "$PHOTO" "$PDF" "$WORK/sources/big.bin" "$WORK/sources/empty.txt" "$WORK/sources/CON.txt"; do
  want=$(digest "$source")
  found=""
  for file in "$RECEIVED"/*(N); do
    [[ $(digest "$file") == "$want" ]] && { found=$file; break; }
  done
  [[ -n $found ]] && pass "$(basename "$source") landed intact as $(basename "$found")" || fail "$(basename "$source") landed intact"
done
[[ -f "$RECEIVED/_CON.txt" ]] && pass "reserved name stored as _CON.txt" || fail "reserved name stored as _CON.txt"
[[ $(cat "$RECEIVED/Text 1.txt" 2>/dev/null) == "$TEXT" ]] && pass "text landed as Text 1.txt" || fail "text landed as Text 1.txt"
grep -q "^link .* $LINK" "$WORK/receiver.log" && pass "link received" || fail "link received"
batch=$(grep -c "^received" "$WORK/receiver.log")
[[ $batch -eq 8 ]] && pass "8 files received in all" || fail "8 files received in all (got $batch)"
grep -q "^failed" "$WORK/receiver.log" && fail "no failed transfers" || pass "no failed transfers"
[[ -z $(ls "$WORK/receiver/Partials" 2>/dev/null) ]] && pass "no partials left behind" || fail "no partials left behind"

echo "== receiver log"
grep -E "^(listening|paired|received|link|failed|connection ended)" "$WORK/receiver.log" | sed -E 's/sha256=[0-9a-f]{64}/sha256=…/'
echo "== $passed passed, $failed failed"
[[ $failed -eq 0 ]]
