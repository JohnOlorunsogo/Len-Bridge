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

CAM_EXT_REL="Contents/Library/SystemExtensions/com.tekskillz.lensbridge.cameraextension.systemextension"

# Prints the reasons a built LensBridge.app cannot register its camera extension; prints nothing
# when it can. macOS only activates the extension when the host is signed with the
# system-extension.install entitlement AND both bundles embed a provisioning profile granting it.
camera_extension_problems() {
  local app="$1"
  local ext="${app}/${CAM_EXT_REL}"
  [[ -d "${ext}" ]] || echo "  - camera extension is not embedded (${CAM_EXT_REL})"
  [[ -f "${app}/Contents/embedded.provisionprofile" ]] || echo "  - LensBridge.app has no embedded provisioning profile"
  [[ ! -d "${ext}" || -f "${ext}/Contents/embedded.provisionprofile" ]] || echo "  - camera extension has no embedded provisioning profile"
  if ! codesign -d --entitlements - --xml "${app}" 2>/dev/null | grep -q "com.apple.developer.system-extension.install"; then
    echo "  - LensBridge.app is not signed with com.apple.developer.system-extension.install"
  fi
  codesign --verify --deep --strict "${app}" >/dev/null 2>&1 || echo "  - code signature does not verify (codesign --verify --deep --strict)"
}

provisioned_xcodebuild() {
  (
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
  )
}

SIGNING_MODE_BEFORE="$(swift "${SCRIPT_DIR}/configure_macos_xcodeproj.swift" --print-signing-mode)"
echo "[LensBridge] Attempting provisioned System Extension build (-allowProvisioningUpdates, Team A94Y64M4JL)..."
PROVISIONED_BUILD=false
if provisioned_xcodebuild; then
  PROVISIONED_BUILD=true
  echo "[LensBridge] Provisioned build succeeded with Team A94Y64M4JL System Extension profile."
  # The first provisioned build is what downloads the macOS profile. Re-run the configurator so
  # the project switches to Automatic signing (and Debug to DebugSystemExtension.entitlements),
  # then rebuild once so this install already carries them.
  swift "${SCRIPT_DIR}/configure_macos_xcodeproj.swift"
  if [[ "${SIGNING_MODE_BEFORE}" != "provisioned" ]] && \
     [[ "$(swift "${SCRIPT_DIR}/configure_macos_xcodeproj.swift" --print-signing-mode)" == "provisioned" ]]; then
    echo "[LensBridge] macOS provisioning profile now present; rebuilding with it..."
    provisioned_xcodebuild
  fi
else
  echo "[LensBridge] WARN: Xcode Automatic Provisioning failed (no Xcode Apple ID account or missing macOS profile)."
  echo "[LensBridge]       Sign in under Xcode -> Settings -> Accounts (Team A94Y64M4JL) to register"
  echo "[LensBridge]       com.tekskillz.lensbridge & com.tekskillz.lensbridge.cameraextension."
  echo "[LensBridge]       Falling back to local Apple Development debug bundle (in-app preview only)..."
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
PROBLEMS="$(camera_extension_problems "${APP_BUNDLE}")"
if [[ "${PROVISIONED_BUILD}" == "true" && -n "${PROBLEMS}" ]]; then
  echo "ERROR: The provisioned build cannot register the LensBridge camera extension:" >&2
  echo "${PROBLEMS}" >&2
  echo "Not installing it over ${DEST_APP}." >&2
  exit 1
fi

echo "[LensBridge] Installing ${APP_BUNDLE} -> ${DEST_APP}..."
rm -rf "${DEST_APP}"
ditto "${APP_BUNDLE}" "${DEST_APP}"

if [[ "${PROVISIONED_BUILD}" == "true" ]]; then
  echo "[LensBridge] Launching ${DEST_APP} --activate-camera-extension..."
  open -a "${DEST_APP}" --args --activate-camera-extension
  echo "[LensBridge] Approve LensBridge in System Settings -> General -> Login Items & Extensions -> Camera Extensions."
else
  echo "[LensBridge] Launching ${DEST_APP} (Debug preview-only build; CameraExtension NOT provisioned)..."
  open -a "${DEST_APP}"
  echo "[LensBridge] This build cannot provide 'LensBridge Camera' to Zoom/FaceTime/OBS:" >&2
  echo "${PROBLEMS}" >&2
  echo "[LensBridge] Sign in to Xcode -> Settings -> Accounts (Team A94Y64M4JL) and re-run:" >&2
  echo "[LensBridge]   ./scripts/install_sysext.sh ${RAW_CONFIG}" >&2
  # Non-zero so callers cannot mistake the preview-only fallback for a working camera install.
  exit 3
fi
