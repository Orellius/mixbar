#!/bin/bash
# Build MixBar.app (release), install atomically to /Applications/MixBar.app, and launch it.
set -euo pipefail

CDPATH=""
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
cd -- "$ROOT"

"$ROOT/scripts/bundle.sh" release

DEST="/Applications/MixBar.app"
MATCH_REGEX='^/Applications/MixBar\.app/Contents/MacOS/MixBar($| )'

# Stop any running installed copy using an anchored executable regex and wait for exit.
pkill -TERM -f "$MATCH_REGEX" 2>/dev/null || true
EXITED=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if ! pgrep -f "$MATCH_REGEX" >/dev/null 2>&1; then
    EXITED=1
    break
  fi
  sleep 0.2
done

if [ "$EXITED" -eq 0 ]; then
  echo "old MixBar did not exit on SIGTERM; escalating to SIGKILL" >&2
  pkill -KILL -f "$MATCH_REGEX" 2>/dev/null || true
  sleep 0.3
  if pgrep -f "$MATCH_REGEX" >/dev/null 2>&1; then
    echo "error: old MixBar process is still running; aborting install" >&2
    exit 1
  fi
fi

# Atomic swap so a failed copy never deletes the previously installed bundle.
STAGE="/Applications/.MixBar.app.stage.$$"
OLD="/Applications/.MixBar.app.old.$$"
cleanup() {
  if [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -d "$OLD" ]; then rm -rf "$OLD"; fi
}
trap cleanup EXIT

ditto "$ROOT/MixBar.app" "$STAGE"
if [ -e "$DEST" ]; then
  mv "$DEST" "$OLD"
fi
if ! mv "$STAGE" "$DEST"; then
  [ -e "$OLD" ] && mv "$OLD" "$DEST"
  echo "error: failed to swap staged bundle into $DEST" >&2
  exit 1
fi
if [ -d "$OLD" ]; then rm -rf "$OLD"; fi

open "$DEST"
echo "installed and launched $DEST"
