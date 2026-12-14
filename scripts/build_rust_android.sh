#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"

PROFILE="${1:-debug}"
CARGO_FLAGS=()
if [[ "${PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "${ANDROID_NDK_HOME}" ]]; then
  echo "ERROR: ANDROID_NDK_HOME is not set or directory is missing." >&2
  exit 1
fi

JNI_LIBS_DIR="${ROOT_DIR}/apps/android_app/android/app/src/main/jniLibs"
mkdir -p "${JNI_LIBS_DIR}"

echo "[LensBridge] Building lensbridge-ffi (${PROFILE}) for Android (arm64-v8a, x86_64)..."
(
  cd "${ROOT_DIR}/rust"
  if command -v cargo-ndk >/dev/null 2>&1; then
    cargo ndk \
      --platform 29 \
      -t arm64-v8a \
      -t x86_64 \
      -o "${JNI_LIBS_DIR}" \
      build -p lensbridge-ffi ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}
  else
    TOOLCHAIN="${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/darwin-x86_64/bin"
    TARGET_SUBDIR="debug"
    if [[ "${PROFILE}" == "release" ]]; then
      TARGET_SUBDIR="release"
    fi

    CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${TOOLCHAIN}/aarch64-linux-android29-clang" \
    CC_aarch64_linux_android="${TOOLCHAIN}/aarch64-linux-android29-clang" \
    AR_aarch64_linux_android="${TOOLCHAIN}/llvm-ar" \
      cargo build -p lensbridge-ffi --target aarch64-linux-android ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}

    CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER="${TOOLCHAIN}/x86_64-linux-android29-clang" \
    CC_x86_64_linux_android="${TOOLCHAIN}/x86_64-linux-android29-clang" \
    AR_x86_64_linux_android="${TOOLCHAIN}/llvm-ar" \
      cargo build -p lensbridge-ffi --target x86_64-linux-android ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}

    mkdir -p "${JNI_LIBS_DIR}/arm64-v8a" "${JNI_LIBS_DIR}/x86_64"
    cp "${ROOT_DIR}/rust/target/aarch64-linux-android/${TARGET_SUBDIR}/liblensbridge_ffi.so" \
       "${JNI_LIBS_DIR}/arm64-v8a/liblensbridge_ffi.so"
    cp "${ROOT_DIR}/rust/target/x86_64-linux-android/${TARGET_SUBDIR}/liblensbridge_ffi.so" \
       "${JNI_LIBS_DIR}/x86_64/liblensbridge_ffi.so"
  fi
)

echo "[LensBridge] Android JNI libraries ready in ${JNI_LIBS_DIR}"
