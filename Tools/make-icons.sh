#!/bin/zsh
# Regenerates every app icon from the one source image, Design/AppIcon-1024.png (1024 x 1024, opaque).
# Offline; uses only sips and the system python3. Run from the Terminal panel: sips writes to the
# per-user temp folder, which the agent sandbox blocks.
# Usage: Tools/make-icons.sh   (from the repository root)
set -eu
cd "$(dirname "$0")/.."

SRC=Design/AppIcon-1024.png
IOS=Apps/FlickitiOS/Assets.xcassets/AppIcon.appiconset
MAC=Apps/FlickitMac/Assets.xcassets/AppIcon.appiconset
WIN=windows/Flickit.App/Assets
TMP=build/icons
mkdir -p "$IOS" "$MAC" "$WIN" "$TMP"

w=$(sips -g pixelWidth "$SRC" | awk '/pixelWidth/ {print $2}')
h=$(sips -g pixelHeight "$SRC" | awk '/pixelHeight/ {print $2}')
[[ "$w" == 1024 && "$h" == 1024 ]] || { echo "need a 1024 x 1024 source, got ${w} x ${h}"; exit 1; }

resize() { sips -z "$1" "$1" "$SRC" --out "$2" > /dev/null; }

# iOS: one 1024 image; Xcode derives the other sizes.
cp "$SRC" "$IOS/AppIcon-1024.png"

# macOS: 16 to 512 points, at 1x and 2x.
for pt in 16 32 128 256 512; do
  resize $pt "$MAC/icon_${pt}x${pt}.png"
  resize $((pt * 2)) "$MAC/icon_${pt}x${pt}@2x.png"
done

# Windows: one .ico with PNG-encoded entries (supported since Windows Vista).
sizes=(16 20 24 32 40 48 64 128 256)
for px in $sizes; do resize $px "$TMP/win-$px.png"; done
python3 -I - "$WIN/Flickit.ico" $TMP/win-*.png <<'PY'
import struct, sys, re
out, files = sys.argv[1], sys.argv[2:]
files.sort(key=lambda f: int(re.search(r'win-(\d+)\.png$', f).group(1)))
blobs = [open(f, 'rb').read() for f in files]
sizes = [int(re.search(r'win-(\d+)\.png$', f).group(1)) for f in files]
header = struct.pack('<HHH', 0, 1, len(blobs))
offset = 6 + 16 * len(blobs)
entries = b''
for size, blob in zip(sizes, blobs):
    dim = 0 if size >= 256 else size
    entries += struct.pack('<BBBBHHII', dim, dim, 0, 0, 1, 32, len(blob), offset)
    offset += len(blob)
with open(out, 'wb') as f:
    f.write(header + entries + b''.join(blobs))
PY

echo "icons written: $IOS, $MAC, $WIN/Flickit.ico"
