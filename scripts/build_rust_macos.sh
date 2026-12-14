#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"

PROFILE="${1:-debug}"
CARGO_FLAGS=()
TARGET_SUBDIR="debug"
if [[ "${PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
  TARGET_SUBDIR="release"
fi

HOST_ARCH="$(uname -m)"
if [[ "${HOST_ARCH}" == "arm64" ]]; then
  RUST_TARGET="aarch64-apple-darwin"
else
  RUST_TARGET="x86_64-apple-darwin"
fi

echo "[LensBridge] Building lensbridge-ffi (${PROFILE}) for ${RUST_TARGET}..."
(
  cd "${ROOT_DIR}/rust"
  MACOSX_DEPLOYMENT_TARGET=13.0 \
    cargo build -p lensbridge-ffi --target "${RUST_TARGET}" ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}
)

OUT_DIR="${ROOT_DIR}/apps/macos_app/macos/RustLibs"
mkdir -p "${OUT_DIR}"

cp "${ROOT_DIR}/rust/target/${RUST_TARGET}/${TARGET_SUBDIR}/liblensbridge_ffi.a" \
   "${OUT_DIR}/liblensbridge_ffi.a"

if [[ -f "${ROOT_DIR}/rust/target/${RUST_TARGET}/${TARGET_SUBDIR}/liblensbridge_ffi.dylib" ]]; then
  cp "${ROOT_DIR}/rust/target/${RUST_TARGET}/${TARGET_SUBDIR}/liblensbridge_ffi.dylib" \
     "${OUT_DIR}/liblensbridge_ffi.dylib"
fi

if [[ -f "${ROOT_DIR}/rust/lensbridge-ffi/include/lensbridge_media_ffi.h" ]]; then
  cp "${ROOT_DIR}/rust/lensbridge-ffi/include/lensbridge_media_ffi.h" \
     "${OUT_DIR}/lensbridge_media_ffi.h"
fi

echo "[LensBridge] macOS Rust artifacts ready in ${OUT_DIR}"
