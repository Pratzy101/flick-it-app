#!/bin/zsh
# Makes the zip you copy to a Windows PC to build Flick-it there: windows/, the protocol test
# vectors, and the docs the PC session works from (PC_BRIEF, PLAYBOOK, FIELD_TEST, WINDOWS).
# No git history. PC_BRIEF is private: the zip is for the owner's PC only. Local only; nothing is uploaded.
#
#   Tools/package-windows-source.sh [git ref, default HEAD]
#
# Output: build/dist/Flick-it-windows-src-<short sha>.zip. Committed files only: commit first.
set -eu
cd "${0:A:h}/.."

ref=${1:-HEAD}
short=$(git rev-parse --short "$ref^{commit}")
git cat-file -e "$ref:windows/Flickit.App/Flickit.App.csproj" 2>/dev/null \
  || { echo "$ref has no windows/Flickit.App. Use the branch with the Windows app."; exit 1; }

mkdir -p build/dist
zip=build/dist/Flick-it-windows-src-$short.zip
rm -f "$zip"
docs=(Docs/test-vectors)
for f in Docs/PC_BRIEF.md Docs/PLAYBOOK.md Docs/FIELD_TEST.md Docs/WINDOWS.md; do
  git cat-file -e "$ref:$f" 2>/dev/null && docs+=("$f")
done
git archive --format=zip -o "$zip" "$ref" windows "${docs[@]}"

echo "Built $zip from $ref ($short)"
shasum -a 256 "$zip"
echo "On the PC: Unblock the zip (Properties), extract to C:\\Flick-it, then follow Docs/PC_BRIEF.md (inside the zip)."
