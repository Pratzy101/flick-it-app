#!/bin/zsh
# Records the main display for N seconds (default 20) and makes a GIF if ffmpeg is available.
# Usage: Tools/record-demo.sh [seconds]
# Needs Screen Recording permission for your terminal (System Settings > Privacy & Security).
# Nothing is downloaded or installed by this script.
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-20}
mkdir -p build/demo
movie=build/demo/flick-it-demo.mov
gif=build/demo/flick-it-demo.gif

echo "Recording ${seconds}s of the main display in 3 seconds. Flick a few items while it runs."
sleep 3
screencapture -v -V "$seconds" -x "$movie"
echo "Saved $movie"

if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -y -loglevel error -i "$movie" \
    -vf "fps=15,scale=1280:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=128[p];[b][p]paletteuse=dither=bayer" \
    "$gif"
  echo "Saved $gif"
else
  echo "ffmpeg not found; keeping the .mov. To make a GIF later: brew install ffmpeg, then rerun."
fi
