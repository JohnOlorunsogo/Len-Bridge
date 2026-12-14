#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"

RAW_CONFIG="${1:-Release}"
PROFILE_LOWER="$(echo "${RAW_CONFIG}" | tr '[:upper:]' '[:lower:]')"
case "${PROFILE_LOWER}" in
  debug)
    CONFIGURATION="Debug"
    ;;
  release)
    CONFIGURATION="Release"
    ;;
  *)
    echo "ERROR: Unsupported configuration '${RAW_CONFIG}'. Expected Debug or Release." >&2
    exit 2
    ;;
esac

"${SCRIPT_DIR}/build_rust_macos.sh" "${PROFILE_LOWER}"
swift "${SCRIPT_DIR}/configure_macos_xcodeproj.swift"

echo "[LensBridge] Refreshing Flutter macOS ephemeral config (${CONFIGURATION})..."
(
  cd "${ROOT_DIR}/apps/macos_app"
  flutter build macos "--${PROFILE_LOWER}" --config-only
)

echo "[LensBridge] Attempting provisioned System Extension build (-allowProvisioningUpdates, Team A94Y64M4JL)..."
if (
  cd "${ROOT_DIR}/apps/macos_app/macos"
  xcodebuild \
    -workspace Runner.xcworkspace \
    -scheme Runner \
    -configuration "${CONFIGURATION}" \
    -derivedDataPath "${ROOT_DIR}/apps/macos_app/build/macos" \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    DEVELOPMENT_TEAM=A94Y64M4JL \
    build
); then
  echo "[LensBridge] Provisioned build succeeded with Team A94Y64M4JL System Extension profile."
else
  echo "[LensBridge] WARN: Xcode Automatic Provisioning could not contact Apple Developer Portal."
  echo "[LensBridge]       Sign in under Xcode -> Settings -> Accounts (Team A94Y64M4JL) to register"
  echo "[LensBridge]       com.tekskillz.lensbridge & com.tekskillz.lensbridge.cameraextension."
  echo "[LensBridge]       Falling back to local Apple Development debug bundle..."
  CONFIGURATION="Debug"
  (
    cd "${ROOT_DIR}/apps/macos_app"
    flutter build macos --debug
  )
fi

APP_BUNDLE="${ROOT_DIR}/apps/macos_app/build/macos/Build/Products/${CONFIGURATION}/LensBridge.app"
if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "ERROR: Expected app bundle at ${APP_BUNDLE} was not found." >&2
  exit 1
fi

DEST_APP="/Applications/LensBridge.app"
echo "[LensBridge] Installing ${APP_BUNDLE} -> ${DEST_APP} for sysextd registration..."
rm -rf "${DEST_APP}"
ditto "${APP_BUNDLE}" "${DEST_APP}"

echo "[LensBridge] Launching ${DEST_APP} --activate-camera-extension..."
open -a "${DEST_APP}" --args --activate-camera-extension
echo "[LensBridge] Approve LensBridge in System Settings -> General -> Login Items & Extensions -> Camera Extensions."
