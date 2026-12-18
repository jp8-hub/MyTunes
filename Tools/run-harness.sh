#!/bin/sh
# Builds the Mac test harness from the app's processing code and runs it.
# Usage: Tools/run-harness.sh <photo> <output folder> [features|all] [brush]
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${TMPDIR:-/tmp}/mytune-harness"
swiftc -O -o "$BIN" \
  "$ROOT"/PhotoAutoEdit/Processing/*.swift \
  "$ROOT"/PhotoAutoEdit/Models/EditRecipe.swift \
  "$ROOT"/Tools/Harness/main.swift 2>&1 | grep -v "^$" || true
"$BIN" "$@"
