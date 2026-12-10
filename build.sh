#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="${ROOT}/AgySense.app"
MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
BIN_DIR="${HOME}/.local/bin"

mkdir -p "${MACOS_DIR}" "${APP_BUNDLE}/Contents/Resources" "${BIN_DIR}"
cp "${ROOT}/app/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
if [ -f "${ROOT}/app/AppIcon.icns" ]; then
  cp "${ROOT}/app/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

echo "Building AgySense menu-bar supervisor..."
swiftc -O -target arm64-apple-macos14.0 "${ROOT}/app/AgySenseApp.swift" \
  -o "${MACOS_DIR}/AgySense" \
  -framework AppKit \
  -framework AVFoundation \
  -framework ApplicationServices \
  -framework CoreGraphics

echo "Building agy-ptt..."
swiftc -O -target arm64-apple-macos14.0 "${ROOT}/audio/main.swift" \
  -o "${MACOS_DIR}/agy-ptt" \
  -framework AVFoundation \
  -framework AppKit \
  -framework CoreGraphics \
  -framework Speech \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${ROOT}/audio/Info.plist"

echo "Building agy-screen..."
swiftc -O -target arm64-apple-macos14.0 "${ROOT}/screen/main.swift" \
  -o "${MACOS_DIR}/agy-screen" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  -framework UniformTypeIdentifiers

codesign --force --deep --sign - "${APP_BUNDLE}" 2>/dev/null || true

ln -sf "${MACOS_DIR}/agy-ptt" "${BIN_DIR}/agy-ptt"
ln -sf "${MACOS_DIR}/agy-screen" "${BIN_DIR}/agy-screen"

echo ""
echo "Built: ${APP_BUNDLE}"
echo "CLI symlinks:"
echo "  ${BIN_DIR}/agy-ptt    -> ${MACOS_DIR}/agy-ptt"
echo "  ${BIN_DIR}/agy-screen -> ${MACOS_DIR}/agy-screen"
echo ""
echo "Launch with: open \"${APP_BUNDLE}\""
