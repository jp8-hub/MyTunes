#!/bin/sh
# Regression gate, run before every build that goes to the phone: every shape tool at
# -100/-50/+50/+100 on the self-test photos, plus the owner's private test photos when the
# folder ../Testfotos-privat exists on this Mac (it is outside the repository and never committed).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${TMPDIR:-/tmp}/mytune-gate"
swiftc -O -o "$BIN" "$ROOT"/PhotoAutoEdit/Processing/*.swift "$ROOT"/PhotoAutoEdit/Models/EditRecipe.swift \
  "$ROOT"/Tools/Gate/main.swift 2>&1 | grep -v "^$" || true
set -- "$ROOT"/PhotoAutoEdit/SelfTest/selftest-* "$ROOT"/Tools/Gate/photos/*.jpg
PRIVATE="$ROOT/../Testfotos-privat"
if [ -d "$PRIVATE" ]; then
  for f in "$PRIVATE"/*; do case "$f" in *.jpg|*.jpeg|*.JPG|*.JPEG|*.heic|*.HEIC|*.png) set -- "$@" "$f";; esac; done
fi
LAMA_MODEL="$ROOT/PhotoAutoEdit/AI/LaMa.mlpackage" "$BIN" "$@" 2>&1 | grep -v "FBBA\|^\[MyTune\]"
