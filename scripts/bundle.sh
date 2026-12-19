#!/bin/bash
# Build MixBar and wrap it into MixBar.app (menu bar agent, LSUIElement).
# Detects a valid signing certificate dynamically so TCC grants survive rebuilds.
set -euo pipefail

CDPATH=""
LC_ALL=C
export LC_ALL
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
cd -- "$ROOT"

case "${1:-release}" in
  debug|Debug) CONFIG="debug" ;;
  release|Release) CONFIG="release" ;;
  *)
    echo "usage: $0 [debug|release]" >&2
    exit 1
    ;;
esac

SANDBOX_FLAGS=()
case "${MIXBAR_IN_SANDBOX:-}" in
  1|true|TRUE|yes|YES) SANDBOX_FLAGS+=("--disable-sandbox") ;;
esac

list_valid_identities() {
  security find-identity -v -p codesigning
}

IDENTITIES=""
if ! IDENTITIES="$(list_valid_identities)"; then
  echo "warning: security find-identity failed; keychain may be locked" >&2
  IDENTITIES=""
fi

detect_sign_identity() {
  if [ -n "${MIXBAR_SIGN_IDENTITY:-}" ]; then
    printf '%s' "$MIXBAR_SIGN_IDENTITY"
    return 0
  fi
  local sha
  sha="$(awk '$2 ~ /^[0-9A-Fa-f]{40}$/ && index($0, $2 " \"Developer ID Application:") > 0 { print $2; exit }' <<< "$IDENTITIES")"
  if [ -n "$sha" ]; then
    printf '%s' "$sha"
    return 0
  fi
  sha="$(awk '$2 ~ /^[0-9A-Fa-f]{40}$/ && index($0, $2 " \"Apple Development:") > 0 { print $2; exit }' <<< "$IDENTITIES")"
  if [ -n "$sha" ]; then
    printf '%s' "$sha"
    return 0
  fi
  printf '%s' "-"
}

is_developer_id_identity() {
  local target="$1"
  [ -n "$target" ] && [ "$target" != "-" ] || return 1
  TARGET="$target" awk '
    BEGIN { t = tolower(ENVIRON["TARGET"]) }
    $2 ~ /^[0-9A-Fa-f]{40}$/ && index($0, $2 " \"Developer ID Application:") > 0 {
      if (tolower($2) == t) { found = 1 }
      if (match($0, /"[^"]+"/)) {
        cn = tolower(substr($0, RSTART + 1, RLENGTH - 2))
        if (cn == t) { found = 1 }
      }
    }
    END { exit(found ? 0 : 1) }
  ' <<< "$IDENTITIES"
}

SIGN_ID="$(detect_sign_identity)"
if [ -z "${SIGN_ID//[[:space:]]/}" ]; then
  echo "error: empty or whitespace signing identity" >&2
  exit 1
fi
echo "building MixBar ($CONFIG), signing identity: $SIGN_ID"

swift build -c "$CONFIG" ${SANDBOX_FLAGS[@]+"${SANDBOX_FLAGS[@]}"} -Xswiftc -warnings-as-errors
BIN="$ROOT/.build/$CONFIG/MixBar"
[ -f "$BIN" ] || { echo "error: missing built binary $BIN" >&2; exit 1; }

APP="$ROOT/MixBar.app"
STAGE="$(mktemp -d "$ROOT/.MixBar.app.stage.XXXXXX")"
chmod 755 "$STAGE"
OLD_APP=""
cleanup() {
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -n "$OLD_APP" ] && [ -d "$OLD_APP" ]; then rm -rf "$OLD_APP"; fi
}
trap cleanup EXIT

mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
install -m 755 "$BIN" "$STAGE/Contents/MacOS/MixBar"

cat > "$STAGE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MixBar</string>
  <key>CFBundleIdentifier</key><string>com.orellius.mixbar</string>
  <key>CFBundleExecutable</key><string>MixBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>8</string>
  <key>CFBundleShortVersionString</key><string>1.2.5</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>com.orellius.mixbar</string>
      <key>CFBundleURLSchemes</key><array><string>mixbar</string></array>
    </dict>
  </array>
  <key>NSAudioCaptureUsageDescription</key>
  <string>MixBar routes an app's own audio through itself to apply per-app volume and output routing. Audio is never recorded or stored.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>MixBar uses CoreAudio process taps for per-app volume control. It never accesses the microphone or records audio.</string>
</dict></plist>
PLIST
plutil -lint "$STAGE/Contents/Info.plist" >/dev/null

EXTRA_FLAGS=()
if [ "$SIGN_ID" != "-" ]; then
  if is_developer_id_identity "$SIGN_ID"; then
    EXTRA_FLAGS+=(--options runtime --timestamp)
  fi
else
  echo "warning: no signing certificate found; falling back to ad-hoc signing (TCC grants will reset on rebuild)" >&2
fi

codesign --force --sign "$SIGN_ID" --identifier com.orellius.mixbar ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$STAGE"
codesign --verify --deep --strict --verbose=2 "$STAGE"
codesign -d -r- "$STAGE" 2>&1 || true

# Atomic swap into ./MixBar.app so a failed build never leaves a broken bundle.
if [ -e "$APP" ]; then
  OLD_APP="$ROOT/.MixBar.app.old.$$"
  mv "$APP" "$OLD_APP"
fi
mv "$STAGE" "$APP"
STAGE=""
if [ -n "$OLD_APP" ] && [ -d "$OLD_APP" ]; then
  rm -rf "$OLD_APP"
  OLD_APP=""
fi

echo "built $APP"
