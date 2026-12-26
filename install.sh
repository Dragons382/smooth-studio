#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if ! xcode-select -p >/dev/null 2>&1; then
  printf '%s\n' 'Install Apple Command Line Tools first: xcode-select --install' 'After installation, run this script again.'
  exit 1
fi
DEST_DIR="${SMOOTHSTUDIO_DEST_DIR:-$HOME/Applications}"
APP="$DEST_DIR/Smooth Studio.app"
if [[ -d "$APP" ]]; then
  echo "Already installed: $APP"
  echo 'Keeping the existing build and its macOS permission.'
  if [[ "${1:-}" != --no-open ]]; then /usr/bin/open "$APP"; fi
  exit 0
fi
if [[ -d "/Applications/Smooth Studio.app" && -z "${SMOOTHSTUDIO_DEST_DIR:-}" ]]; then
  echo 'Smooth Studio is already in Applications. Keeping that build.'
  if [[ "${1:-}" != --no-open ]]; then /usr/bin/open "/Applications/Smooth Studio.app"; fi
  exit 0
fi
mkdir -p "$DEST_DIR"
STAGE="$(mktemp -d "$DEST_DIR/.smoothstudio-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
BUILD="$STAGE/Smooth Studio.app"
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"
cp Info.plist "$BUILD/Contents/Info.plist"
cp Resources/AudioLab.icns "$BUILD/Contents/Resources/"
/usr/bin/xcrun clang -O3 -fobjc-arc -framework Cocoa -framework CoreAudio -framework AudioToolbox -framework ServiceManagement AudioLab.m -o "$BUILD/Contents/MacOS/AudioLab"
/usr/bin/codesign --force --sign - "$BUILD"
/usr/bin/codesign --verify --strict "$BUILD"
"$BUILD/Contents/MacOS/AudioLab" --self-test
mv "$BUILD" "$APP"
echo "Installed: $APP"
echo 'Open Smooth Studio, click Start processing, and grant System Audio Recording if macOS requests it.'
if [[ "${1:-}" != --no-open ]]; then /usr/bin/open "$APP"; fi
