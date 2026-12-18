#!/bin/sh
# Downloads LaMa (Apache-2.0), the on-device AI model that removes people and things,
# into PhotoAutoEdit/AI. It is ~210 MB, so it is not stored in git.
# Source: https://huggingface.co/mlboydaisuke/LaMa-CoreML (converted from advimman/lama).
# Without it the app still works and falls back to the simpler patch fill.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/PhotoAutoEdit/AI/LaMa.mlpackage"
BASE="https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/main/LaMa.mlpackage"
mkdir -p "$DEST/Data/com.apple.CoreML/weights"
for f in Manifest.json Data/com.apple.CoreML/model.mlmodel Data/com.apple.CoreML/weights/weight.bin; do
  echo "Downloading $f"
  curl -fL --retry 4 -o "$DEST/$f" "$BASE/$f"
done
echo "Done: $DEST"
