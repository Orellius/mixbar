#!/bin/bash
# Build MixBar and wrap it into MixBar.app (menu bar agent, LSUIElement).
# Detects a valid signing certificate dynamically so TCC grants survive rebuilds.
set -euo pipefail

CDPATH=""
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

case "${1:-release}" in
  debug|Debug) CONFIG="debug" ;;
  release|Release) CONFIG="release" ;;
  *)
    echo "usage: $0 [debug|release]" >&2
    exit 1
    ;;
esac

SANDBOX_FLAGS=()
if [ -n "${MIXBAR_IN_SANDBOX:-}" ]; then
  SANDBOX_FLAGS+=("--disable-sandbox")
fi

list_valid_identities() {
  security find-identity -v -p codesigning 2>/dev/null \
    | awk '!/CSSMERR|REVOKED|EXPIRED/ && $2 ~ /^[0-9A-Fa-f]{40}$/'
}

detect_sign_identity() {
  if [ -n "${MIXBAR_SIGN_IDENTITY:-}" ]; then
    printf '%s' "$MIXBAR_SIGN_IDENTITY"
    return 0
  fi
  local identities sha
  identities="$(list_valid_identities || true)"
  sha="$(awk '/"Developer ID Application:/ { print $2; exit }' <<< "$identities")"
  if [ -n "$sha" ]; then
    printf '%s' "$sha"
    return 0
  fi
  sha="$(awk '/"Apple Development:/ { print $2; exit }' <<< "$identities")"
  if [ -n "$sha" ]; then
    printf '%s' "$sha"
    return 0
  fi
  printf '%s' "-"
}

SIGN_ID="$(detect_sign_identity)"
echo "building MixBar ($CONFIG), signing identity: $SIGN_ID"

swift build -c "$CONFIG" ${SANDBOX_FLAGS[@]+"${SANDBOX_FLAGS[@]}"} -Xswiftc -warnings-as-errors
BIN="$ROOT/.build/$CONFIG/MixBar"
APP="$ROOT/MixBar.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MixBar"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MixBar</string>
  <key>CFBundleIdentifier</key><string>com.orellius.mixbar</string>
  <key>CFBundleExecutable</key><string>MixBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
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

EXTRA_FLAGS=()
if [ "$SIGN_ID" != "-" ]; then
  IDENTITIES="$(list_valid_identities || true)"
  if printf '%s\n' "$IDENTITIES" | grep -F "$SIGN_ID" | grep "Developer ID Application:" >/dev/null 2>&1; then
    EXTRA_FLAGS+=(--options runtime --timestamp)
  fi
else
  echo "warning: no signing certificate found; falling back to ad-hoc signing (TCC grants will reset on rebuild)" >&2
fi

codesign --force --sign "$SIGN_ID" --identifier com.orellius.mixbar ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d -r- "$APP" 2>&1 || true

echo "built $APP"
