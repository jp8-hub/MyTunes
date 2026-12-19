#!/bin/sh
# Gets LaMa (Apache-2.0), the on-device AI model that removes people and things, into
# PhotoAutoEdit/AI. It is ~210 MB, so it is not stored in git. The app build fails without it.
#
# Our own copy is a release asset of this repository (MyTunes, release "model-lama-v1"); the
# original conversion (huggingface.co/mlboydaisuke/LaMa-CoreML, from advimman/lama) is only a
# fallback. Either way every file must match the checksums below, or nothing is kept.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/PhotoAutoEdit/AI/LaMa.mlpackage"
OWN="https://github.com/jp8-hub/MyTunes/releases/download/model-lama-v1/LaMa.mlpackage.zip"
FALLBACK="https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/main/LaMa.mlpackage"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

check() {
  (cd "$1" && shasum -a 256 -c - <<SUMS
c814fff3cedf827c044094545ef80b0280b6cb8dd0e5c0bcf69fd31921191e58  Manifest.json
06a100ef99e0fd16326a3a8c4a687d13f7b26f544ea906a75338932d8554f953  Data/com.apple.CoreML/model.mlmodel
d0541f6044a94cd4982bfdac074fc1ccfe11d8f1f590c299d6b5071b501fc184  Data/com.apple.CoreML/weights/weight.bin
SUMS
  )
}

if [ -d "$DEST" ] && check "$DEST" >/dev/null 2>&1; then echo "Model already here and correct."; exit 0; fi

echo "Downloading our copy of the model…"
if curl -fL --retry 4 -o "$TMP/model.zip" "$OWN" && (cd "$TMP" && unzip -q model.zip) && check "$TMP/LaMa.mlpackage"; then
  :
else
  echo "Our copy is not available; using the original conversion."
  rm -rf "$TMP/LaMa.mlpackage"
  mkdir -p "$TMP/LaMa.mlpackage/Data/com.apple.CoreML/weights"
  for f in Manifest.json Data/com.apple.CoreML/model.mlmodel Data/com.apple.CoreML/weights/weight.bin; do
    curl -fL --retry 4 -o "$TMP/LaMa.mlpackage/$f" "$FALLBACK/$f"
  done
  check "$TMP/LaMa.mlpackage"
fi
rm -rf "$DEST"
mkdir -p "$(dirname "$DEST")"
mv "$TMP/LaMa.mlpackage" "$DEST"
echo "Done: $DEST (checksums verified)"
