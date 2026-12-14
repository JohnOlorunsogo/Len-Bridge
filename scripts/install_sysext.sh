#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"

CONFIGURATION="${1:-Debug}"
APP_BUNDLE="${ROOT_DIR}/apps/macos_app/build/macos/Build/Products/${CONFIGURATION}/LensBridge.app"

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "[LensBridge] Built bundle not found at ${APP_BUNDLE}. Building macOS app first..."
  "${SCRIPT_DIR}/build_rust_macos.sh" "$(echo "${CONFIGURATION}" | tr '[:upper:]' '[:lower:]')"
  (
    cd "${ROOT_DIR}/apps/macos_app"
    if [[ "${CONFIGURATION}" == "Release" ]]; then
      flutter build macos --release
    else
      flutter build macos --debug
    fi
  )
fi

DEST_APP="/Applications/LensBridge.app"
echo "[LensBridge] Installing ${APP_BUNDLE} -> ${DEST_APP} for sysextd registration..."
rm -rf "${DEST_APP}"
ditto "${APP_BUNDLE}" "${DEST_APP}"

echo "[LensBridge] Launching ${DEST_APP} --activate-camera-extension..."
open -a "${DEST_APP}" --args --activate-camera-extension
echo "[LensBridge] Approve LensBridge in System Settings -> General -> Login Items & Extensions -> Camera Extensions."
