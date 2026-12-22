#!/usr/bin/env bash
# Provisioning-profile helpers for re-signing LensBridge bundles outside Xcode.
# Sourced by notarize_release.sh. Every function writes errors to stderr and returns non-zero.

LENSBRIDGE_TEAM_ID="${LENSBRIDGE_TEAM_ID:-A94Y64M4JL}"

# Decodes a CMS-signed provisioning profile into an XML plist at $2.
decode_profile() {
  local profile="$1" out="$2"
  if ! security cms -D -i "${profile}" > "${out}" 2>/dev/null || ! plutil -lint -s "${out}" >/dev/null 2>&1; then
    echo "ERROR: ${profile} is not a readable provisioning profile." >&2
    return 1
  fi
}

# Checks that $1 is an unexpired Developer ID (all-devices) macOS profile of our team for
# bundle id $2. With $3 == "sysext" it must also grant system-extension.install.
validate_developer_id_profile() {
  local profile="$1" bundle_id="$2" need="${3:-}"
  local decoded
  decoded="$(mktemp)"
  decode_profile "${profile}" "${decoded}" || { rm -f "${decoded}"; return 1; }

  local pb=/usr/libexec/PlistBuddy problems=()
  "${pb}" -c "Print :Platform" "${decoded}" 2>/dev/null | grep -qx '[[:space:]]*OSX' \
    || problems+=("it is not a macOS profile")
  "${pb}" -c "Print :TeamIdentifier:0" "${decoded}" 2>/dev/null | grep -qx "${LENSBRIDGE_TEAM_ID}" \
    || problems+=("it is not for team ${LENSBRIDGE_TEAM_ID}")
  [[ "$("${pb}" -c "Print :Entitlements:com.apple.application-identifier" "${decoded}" 2>/dev/null)" \
      == "${LENSBRIDGE_TEAM_ID}.${bundle_id}" ]] \
    || problems+=("its App ID is not ${LENSBRIDGE_TEAM_ID}.${bundle_id}")
  [[ "$("${pb}" -c "Print :ProvisionsAllDevices" "${decoded}" 2>/dev/null)" == "true" ]] \
    || problems+=("it is not a Developer ID profile (ProvisionsAllDevices is not set)")
  if [[ "${need}" == "sysext" ]]; then
    [[ "$("${pb}" -c "Print :Entitlements:com.apple.developer.system-extension.install" "${decoded}" 2>/dev/null)" == "true" ]] \
      || problems+=("it does not grant com.apple.developer.system-extension.install")
  fi
  local expiry
  # ISO 8601 in UTC, e.g. 2027-10-28T15:27:55Z.
  expiry="$(plutil -extract ExpirationDate raw -o - "${decoded}" 2>/dev/null || true)"
  if [[ -z "${expiry}" ]] || \
     [[ "$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "${expiry}" +%s 2>/dev/null || echo 0)" -le "$(date +%s)" ]]; then
    problems+=("it has expired")
  fi
  rm -f "${decoded}"

  if [[ ${#problems[@]} -gt 0 ]]; then
    echo "ERROR: ${profile} cannot sign ${bundle_id}:" >&2
    printf '  - %s\n' "${problems[@]}" >&2
    return 1
  fi
}

# Writes to $3 the entitlements to sign with: base entitlements $1 plus the application and team
# identifiers from profile $2 (Xcode adds these itself; a manual codesign must too, or AMFI
# finds no match with the embedded profile). get-task-allow is dropped: notarization rejects it.
write_signing_entitlements() {
  local base="$1" profile="$2" out="$3"
  local decoded pb=/usr/libexec/PlistBuddy
  decoded="$(mktemp)"
  decode_profile "${profile}" "${decoded}" || { rm -f "${decoded}"; return 1; }
  local app_id
  app_id="$("${pb}" -c "Print :Entitlements:com.apple.application-identifier" "${decoded}")"
  rm -f "${decoded}"

  cp "${base}" "${out}"
  "${pb}" -c "Delete :com.apple.security.get-task-allow" "${out}" >/dev/null 2>&1 || true
  "${pb}" -c "Delete :com.apple.application-identifier" "${out}" >/dev/null 2>&1 || true
  "${pb}" -c "Delete :com.apple.developer.team-identifier" "${out}" >/dev/null 2>&1 || true
  "${pb}" -c "Add :com.apple.application-identifier string ${app_id}" "${out}"
  "${pb}" -c "Add :com.apple.developer.team-identifier string ${LENSBRIDGE_TEAM_ID}" "${out}"
}
