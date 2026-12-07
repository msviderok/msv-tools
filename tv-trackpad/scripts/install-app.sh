#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="TVTrackpad"
APP_BUNDLE="/Applications/${APP_NAME}.app"
SIGN_IDENTITY="${SIGN_IDENTITY:-T3 Voice Local Dev}"

echo "Building ${APP_NAME} (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "Stopping any running ${APP_NAME}..."
pkill -f "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" 2>/dev/null || true
sleep 0.3

echo "Packaging ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources/Web"

cp "$BIN_PATH" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp -R "${ROOT_DIR}/Sources/TVTrackpad/Web/"* "${APP_BUNDLE}/Contents/Resources/Web/"

if security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY"; then
  echo "Signing with identity: ${SIGN_IDENTITY}"
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "Warning: '${SIGN_IDENTITY}' not found, falling back to ad-hoc signing"
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "Installed ${APP_BUNDLE}"
open "$APP_BUNDLE"
echo "Launched ${APP_NAME}."
