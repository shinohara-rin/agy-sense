#!/usr/bin/env bash
set -euo pipefail

MODEL="${1:-sensevoice}"
SENSE_HOME="${HOME}/.local/share/agy-sense"
BIN_ROOT="${SENSE_HOME}/sherpa-onnx"
MODELS_ROOT="${SENSE_HOME}/models"
mkdir -p "${SENSE_HOME}" "${MODELS_ROOT}"

# 1. Install prebuilt macOS arm64 sherpa-onnx runtime (28 MB, no compilation)
if [ ! -x "${BIN_ROOT}/bin/sherpa-onnx-offline" ]; then
  echo "Downloading prebuilt sherpa-onnx (macOS arm64, ~28 MB)..."
  TMP_TAR="/tmp/sherpa-onnx-osx.tar.bz2"
  curl -fL "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared-no-tts.tar.bz2" -o "${TMP_TAR}"
  rm -rf "${BIN_ROOT}"
  mkdir -p "${BIN_ROOT}"
  tar -xjf "${TMP_TAR}" -C "${BIN_ROOT}" --strip-components=1
  rm -f "${TMP_TAR}"
  echo "Installed sherpa-onnx -> ${BIN_ROOT}/bin/sherpa-onnx-offline"
else
  echo "sherpa-onnx already installed at ${BIN_ROOT}/bin/sherpa-onnx-offline"
fi

# 2. Download requested int8 ASR model
case "${MODEL}" in
  sensevoice)
    DEST="${MODELS_ROOT}/sense-voice-int8"
    if [ ! -f "${DEST}/model.int8.onnx" ]; then
      echo "Downloading SenseVoice int8 (zh/en/ja/ko/yue + BGM/Speech tags, ~158 MB)..."
      TMP_M="/tmp/sense-voice-int8.tar.bz2"
      curl -fL "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2" -o "${TMP_M}"
      rm -rf "${DEST}"
      mkdir -p "${DEST}"
      tar -xjf "${TMP_M}" -C "${DEST}" --strip-components=1
      rm -f "${TMP_M}"
      echo "Installed SenseVoice int8 -> ${DEST}"
    else
      echo "SenseVoice int8 already installed at ${DEST}"
    fi
    ;;
  paraformer)
    DEST="${MODELS_ROOT}/paraformer-zh-small"
    if [ ! -f "${DEST}/model.int8.onnx" ]; then
      echo "Downloading Paraformer-zh-small int8 (~74 MB)..."
      TMP_M="/tmp/paraformer-zh-small.tar.bz2"
      curl -fL "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-paraformer-zh-small-2024-03-09.tar.bz2" -o "${TMP_M}"
      rm -rf "${DEST}"
      mkdir -p "${DEST}"
      tar -xjf "${TMP_M}" -C "${DEST}" --strip-components=1
      rm -f "${TMP_M}"
      echo "Installed Paraformer-zh-small -> ${DEST}"
    else
      echo "Paraformer-zh-small already installed at ${DEST}"
    fi
    ;;
  *)
    echo "Usage: $0 [sensevoice|paraformer]" >&2
    exit 1
    ;;
esac
