#!/usr/bin/env bash
# LensBridge deterministic local build environment bootstrap.
# Usage: source scripts/env.sh

# Clean up stale or sandbox-injected localhost proxy variables and 10-line
# ephemeral proxy CA files that break Dart pub, Cargo rustls, and Gradle TLS.
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy

for ca_var in \
  SSL_CERT_FILE \
  CURL_CA_BUNDLE \
  GIT_SSL_CAINFO \
  REQUESTS_CA_BUNDLE \
  NODE_EXTRA_CA_CERTS \
  GRPC_DEFAULT_SSL_ROOTS_FILE_PATH \
  AWS_CA_BUNDLE \
  PIP_CERT \
  npm_config_cafile
do
  eval "ca_val=\${$ca_var:-}"
  if [[ -n "${ca_val}" && "${ca_val}" == *"/proxy_cert_"* ]]; then
    unset "${ca_var}"
  fi
done

# Export Java toolchain from Android Studio JBR when available.
if [[ -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
  export PATH="${JAVA_HOME}/bin:${PATH}"
fi

# Export Android SDK, latest installed NDK, and bundled CMake/Ninja.
if [[ -d "${HOME}/Library/Android/sdk" ]]; then
  export ANDROID_HOME="${HOME}/Library/Android/sdk"
  export ANDROID_SDK_ROOT="${ANDROID_HOME}"

  if [[ -d "${ANDROID_HOME}/ndk" ]]; then
    latest_ndk="$(ls -1 "${ANDROID_HOME}/ndk" | sort -V | tail -n 1)"
    if [[ -n "${latest_ndk}" ]]; then
      export ANDROID_NDK_HOME="${ANDROID_HOME}/ndk/${latest_ndk}"
      export ANDROID_NDK_ROOT="${ANDROID_NDK_HOME}"
    fi
  fi

  if [[ -d "${ANDROID_HOME}/cmake" ]]; then
    latest_cmake="$(ls -1 "${ANDROID_HOME}/cmake" | sort -V | tail -n 1)"
    if [[ -n "${latest_cmake}" && -d "${ANDROID_HOME}/cmake/${latest_cmake}/bin" ]]; then
      export PATH="${ANDROID_HOME}/cmake/${latest_cmake}/bin:${PATH}"
    fi
  fi

  export PATH="${ANDROID_HOME}/platform-tools:${PATH}"
fi

# Ensure Cargo and Homebrew binaries are on PATH.
export PATH="${HOME}/.cargo/bin:/opt/homebrew/bin:${PATH}"

# Avoid macOS SecureTransport libcurl HTTP/2 multiplexing stalls against Fastly CDN.
export CARGO_HTTP_MULTIPLEXING=false
export CARGO_HTTP_TIMEOUT=30

