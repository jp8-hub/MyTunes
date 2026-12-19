#!/bin/sh
# Build step: stops the build when the AI model is missing, so no build ships without it.
if [ ! -f "$SRCROOT/PhotoAutoEdit/AI/LaMa.mlpackage/Data/com.apple.CoreML/weights/weight.bin" ]; then
  echo "error: The AI model (LaMa) is missing. Run Tools/get-ai-model.sh, then build again."
  exit 1
fi
