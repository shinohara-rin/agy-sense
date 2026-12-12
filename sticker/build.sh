#!/usr/bin/env bash
set -euo pipefail

STICKER_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${STICKER_DIR}/.." && pwd)"
OUT_DIR="${STICKER_DIR}/bin"
OUT_BIN="${OUT_DIR}/agy-sticker"
BIN_DIR="${HOME}/.local/bin"

mkdir -p "${OUT_DIR}" "${BIN_DIR}"

echo "Building standalone agy-sticker..."
swiftc -O -target arm64-apple-macos14.0 \
  "${STICKER_DIR}/main.swift" \
  "${STICKER_DIR}/StickerDaemon.swift" \
  -o "${OUT_BIN}" \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${STICKER_DIR}/Info.plist"

if [ "${AGY_SKIP_SIGN:-0}" != "1" ]; then
  SIGN_IDENTITY="${AGY_SIGN_IDENTITY:-AgySense Dev}"
  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${SIGN_IDENTITY}\""; then
    echo "Signing agy-sticker with certificate: ${SIGN_IDENTITY}"
    codesign --force --sign "${SIGN_IDENTITY}" "${OUT_BIN}"
  else
    codesign --force --sign - "${OUT_BIN}" 2>/dev/null || true
  fi
fi

if [ "${AGY_SKIP_SYMLINKS:-0}" != "1" ]; then
  ln -sf "${OUT_BIN}" "${BIN_DIR}/agy-sticker"
fi

echo "Built standalone: ${OUT_BIN}"
echo "CLI symlink:      ${BIN_DIR}/agy-sticker -> ${OUT_BIN}"
