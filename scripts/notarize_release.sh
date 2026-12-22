#!/usr/bin/env bash
# Phase 6: LensBridge Developer ID Code-Signing, Notarization & Release Packaging.
#
# Usage:
#   ./scripts/notarize_release.sh [--preflight]
#
# Environment variables (required for live Apple notarization, optional in --preflight):
#   DEVELOPER_ID_APP="Developer ID Application: Tekskillz Technology LLC (A94Y64M4JL)"
#   NOTARY_KEYCHAIN_PROFILE="lensbridge-notary"   # stored via `xcrun notarytool store-credentials`
#   DEVELOPER_ID_HOST_PROFILE=/path/LensBridge_DeveloperID.provisionprofile
#       Developer ID profile for com.tekskillz.lensbridge with the System Extension capability.
#   DEVELOPER_ID_EXT_PROFILE=/path/LensBridgeCamera_DeveloperID.provisionprofile
#       Developer ID profile for com.tekskillz.lensbridge.cameraextension.
#   Both come from developer.apple.com -> Profiles -> Developer ID. macOS refuses to activate the
#   camera extension unless each bundle embeds one matching the Developer ID signature.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"
# shellcheck source=scripts/lib_provisioning.sh
source "${SCRIPT_DIR}/lib_provisioning.sh"

PREFLIGHT_ONLY=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --preflight)
      PREFLIGHT_ONLY=true
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--preflight]"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      echo "Usage: $0 [--preflight]" >&2
      exit 2
      ;;
  esac
done

DIST_DIR="${ROOT_DIR}/dist"
mkdir -p "${DIST_DIR}"

echo "[LensBridge] 1/5 Building release Rust static core (aarch64-apple-darwin)..."
"${SCRIPT_DIR}/build_rust_macos.sh" release

if [[ "${PREFLIGHT_ONLY}" == "true" ]]; then
  echo "[LensBridge] 2/5 Running local bundle preflight verification against Debug LensBridge.app..."
  APP_BUNDLE="${ROOT_DIR}/apps/macos_app/build/macos/Build/Products/Debug/LensBridge.app"
  if [[ ! -d "${APP_BUNDLE}" ]]; then
    (cd "${ROOT_DIR}/apps/macos_app" && flutter build macos --debug)
  fi
  CAM_EXT="${APP_BUNDLE}/Contents/Library/SystemExtensions/com.tekskillz.lensbridge.cameraextension.systemextension"
  AUDIO_DRV="${APP_BUNDLE}/Contents/Resources/LensBridgeAudio.driver"
  codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"
  echo "[LensBridge] Embedded CameraExtension & AudioDriver verification:"
  test -d "${CAM_EXT}"
  test -d "${AUDIO_DRV}"
  codesign --verify --strict --verbose=2 "${CAM_EXT}"
  codesign --verify --strict --verbose=2 "${AUDIO_DRV}"
  ZIP_OUT="${DIST_DIR}/LensBridge-preflight.zip"
  rm -f "${ZIP_OUT}"
  ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_OUT}"
  echo "[LensBridge] Preflight release archive verified cleanly: ${ZIP_OUT}"
  exit 0
fi

DEV_ID="${DEVELOPER_ID_APP:-Developer ID Application: Tekskillz Technology LLC (A94Y64M4JL)}"
if ! security find-identity -v -p codesigning | grep -Fq "${DEV_ID}"; then
  echo "ERROR: Certificate '${DEV_ID}' not found in Keychain." >&2
  echo "Install your Developer ID Application certificate under Team A94Y64M4JL or run with --preflight." >&2
  exit 1
fi

HOST_PROFILE="${DEVELOPER_ID_HOST_PROFILE:-}"
EXT_PROFILE="${DEVELOPER_ID_EXT_PROFILE:-}"
if [[ -z "${HOST_PROFILE}" || -z "${EXT_PROFILE}" ]]; then
  echo "ERROR: Set DEVELOPER_ID_HOST_PROFILE and DEVELOPER_ID_EXT_PROFILE to the Developer ID" >&2
  echo "provisioning profiles for com.tekskillz.lensbridge and its camera extension." >&2
  exit 1
fi
validate_developer_id_profile "${HOST_PROFILE}" com.tekskillz.lensbridge sysext
validate_developer_id_profile "${EXT_PROFILE}" com.tekskillz.lensbridge.cameraextension

echo "[LensBridge] 2/5 Building release LensBridge.app + CameraExtension + LensBridgeAudio.driver..."
(
  cd "${ROOT_DIR}/apps/macos_app"
  flutter build macos --release
)

APP_BUNDLE="${ROOT_DIR}/apps/macos_app/build/macos/Build/Products/Release/LensBridge.app"
CAM_EXT="${APP_BUNDLE}/Contents/Library/SystemExtensions/com.tekskillz.lensbridge.cameraextension.systemextension"
AUDIO_DRV="${APP_BUNDLE}/Contents/Resources/LensBridgeAudio.driver"
CAM_ENT="${ROOT_DIR}/apps/macos_app/macos/CameraExtension/CameraExtension.entitlements"
HOST_ENT="${ROOT_DIR}/apps/macos_app/macos/Runner/Release.entitlements"

test -d "${CAM_EXT}" || { echo "ERROR: Missing CameraExtension at ${CAM_EXT}" >&2; exit 1; }
test -d "${AUDIO_DRV}" || { echo "ERROR: Missing AudioDriver at ${AUDIO_DRV}" >&2; exit 1; }
test -f "${CAM_ENT}" || { echo "ERROR: Missing entitlements at ${CAM_ENT}" >&2; exit 1; }
test -f "${HOST_ENT}" || { echo "ERROR: Missing entitlements at ${HOST_ENT}" >&2; exit 1; }

echo "[LensBridge] 3/5 Embedding Developer ID profiles and re-signing inside-out with Hardened Runtime..."
# The Xcode build embeds development profiles; they do not match a Developer ID signature.
SIGN_TMP="$(mktemp -d)"
trap 'rm -rf "${SIGN_TMP}"' EXIT
cp "${HOST_PROFILE}" "${APP_BUNDLE}/Contents/embedded.provisionprofile"
cp "${EXT_PROFILE}" "${CAM_EXT}/Contents/embedded.provisionprofile"
write_signing_entitlements "${HOST_ENT}" "${HOST_PROFILE}" "${SIGN_TMP}/host.entitlements"
write_signing_entitlements "${CAM_ENT}" "${EXT_PROFILE}" "${SIGN_TMP}/camera.entitlements"

codesign --force --options runtime --timestamp --sign "${DEV_ID}" "${AUDIO_DRV}"
codesign --force --options runtime --timestamp --entitlements "${SIGN_TMP}/camera.entitlements" --sign "${DEV_ID}" "${CAM_EXT}"

if [[ -d "${APP_BUNDLE}/Contents/Frameworks" ]]; then
  # -depth ensures post-order (inside-out) signing so nested dylibs/helpers are signed
  # strictly before their enclosing .framework bundle.
  find "${APP_BUNDLE}/Contents/Frameworks" -depth \( -name "*.dylib" -o -name "*.so" -o -name "*.xpc" -o -name "*.framework" \) -print0 | \
    while IFS= read -r -d '' item; do
      codesign --force --options runtime --timestamp --sign "${DEV_ID}" "${item}"
    done
fi

codesign --force --options runtime --timestamp --entitlements "${SIGN_TMP}/host.entitlements" --sign "${DEV_ID}" "${APP_BUNDLE}"
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"
codesign --verify --strict --verbose=2 "${CAM_EXT}"
codesign --verify --strict --verbose=2 "${AUDIO_DRV}"

ZIP_PATH="${DIST_DIR}/LensBridge-macOS.zip"
DMG_PATH="${DIST_DIR}/LensBridge.dmg"
rm -f "${ZIP_PATH}" "${DMG_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
  echo "[LensBridge] 4/5 Submitting ${ZIP_PATH} to Apple Notary Service (${NOTARY_KEYCHAIN_PROFILE})..."
  xcrun notarytool submit "${ZIP_PATH}" --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" --wait
  xcrun stapler staple "${APP_BUNDLE}"
else
  echo "[LensBridge] 4/5 Skipping notarytool submission (NOTARY_KEYCHAIN_PROFILE not set)."
fi

echo "[LensBridge] 5/5 Packaging drag-and-drop ${DMG_PATH}..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE_DIR}" "${SIGN_TMP}"' EXIT
ditto "${APP_BUNDLE}" "${STAGE_DIR}/LensBridge.app"
ln -s /Applications "${STAGE_DIR}/Applications"
hdiutil create -volname "LensBridge" -srcfolder "${STAGE_DIR}" -ov -format UDZO "${DMG_PATH}"

if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
  codesign --force --timestamp --sign "${DEV_ID}" "${DMG_PATH}"
  xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" --wait
  xcrun stapler staple "${DMG_PATH}"
  spctl --assess --type open --context context:primary-signature --verbose=2 "${DMG_PATH}"
fi

echo "[LensBridge] Release artifacts ready in ${DIST_DIR}"
