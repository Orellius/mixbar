#!/bin/bash
# Build MixBar.app (release), install it to /Applications/MixBar.app, and launch it.
set -euo pipefail

CDPATH=""
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

"$ROOT/scripts/bundle.sh" release

DEST="/Applications/MixBar.app"
pkill -f '/Applications/MixBar.app/Contents/MacOS/MixBar' 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if ! pgrep -f '/Applications/MixBar.app/Contents/MacOS/MixBar' >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

rm -rf "$DEST"
ditto "$ROOT/MixBar.app" "$DEST"
open "$DEST"

echo "installed and launched $DEST"
