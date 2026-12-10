#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
mkdir -p "${BIN_DIR}"

echo "Building agy-ptt..."
swiftc -O -target arm64-apple-macos14.0 "${ROOT}/audio/main.swift" \
  -o "${ROOT}/agy-ptt" \
  -framework AVFoundation \
  -framework AppKit \
  -framework CoreGraphics \
  -framework Speech \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${ROOT}/audio/Info.plist"

echo "Building agy-screen..."
swiftc -O -target arm64-apple-macos14.0 "${ROOT}/screen/main.swift" \
  -o "${ROOT}/agy-screen" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  -framework UniformTypeIdentifiers

ln -sf "${ROOT}/agy-ptt" "${BIN_DIR}/agy-ptt"
ln -sf "${ROOT}/agy-screen" "${BIN_DIR}/agy-screen"

echo "Installed:"
echo "  ${BIN_DIR}/agy-ptt -> ${ROOT}/agy-ptt"
echo "  ${BIN_DIR}/agy-screen -> ${ROOT}/agy-screen"
