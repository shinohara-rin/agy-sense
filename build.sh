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
  -framework CoreGraphics \
  -framework ServiceManagement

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
  -framework AVFoundation \
  -framework CoreAudio \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework ImageIO \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  -framework UniformTypeIdentifiers

# Prefer a stable local Code Signing identity (e.g., "AgySense Dev") so macOS TCC
# never drops Microphone / Screen Recording / Accessibility permissions on rebuild!
SIGN_IDENTITY="${AGY_SIGN_IDENTITY:-AgySense Dev}"
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${SIGN_IDENTITY}\""; then
  echo "Signing with stable certificate: ${SIGN_IDENTITY}"
  codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
else
  echo "Warning: No '${SIGN_IDENTITY}' code-signing cert found; using ad-hoc signing (TCC permissions reset on rebuild)."
  echo "         Run ./scripts/setup-signing-cert.sh once to keep permissions permanently across rebuilds."
  codesign --force --deep --sign - "${APP_BUNDLE}" 2>/dev/null || true
fi

ln -sf "${MACOS_DIR}/agy-ptt" "${BIN_DIR}/agy-ptt"
ln -sf "${MACOS_DIR}/agy-screen" "${BIN_DIR}/agy-screen"

echo ""
echo "Built: ${APP_BUNDLE}"
echo "CLI symlinks:"
echo "  ${BIN_DIR}/agy-ptt    -> ${MACOS_DIR}/agy-ptt"
echo "  ${BIN_DIR}/agy-screen -> ${MACOS_DIR}/agy-screen"
echo ""
echo "Launch with: open \"${APP_BUNDLE}\""
