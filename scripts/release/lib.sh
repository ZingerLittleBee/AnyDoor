# Shared helpers for scripts/release/*.sh. Source it; do not execute it.
# Bash 3.2 compatible: these scripts also run from a maintainer's /bin/bash.
# Variables set here are consumed by the scripts that source this file.
# shellcheck shell=bash disable=SC2034

RELEASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$RELEASE_DIR/../.." && pwd)"

log() { printf '\033[1;34m▸\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# release_conf KEY: print KEY's value from release.conf, or fail.
release_conf() {
  local value
  value="$(sed -n "s/^$1=//p" "$RELEASE_DIR/release.conf")"
  [[ -n "$value" ]] || die "release.conf has no $1"
  printf '%s\n' "$value"
}

# release_conf_optional KEY: print KEY's value from release.conf, possibly
# empty; fail only when the key is absent.
release_conf_optional() {
  grep -q "^$1=" "$RELEASE_DIR/release.conf" || die "release.conf has no $1"
  sed -n "s/^$1=//p" "$RELEASE_DIR/release.conf"
}

# release_build_flags: set RELEASE_BUILD_FLAGS to the universal release build
# flags and MACOS_SDK_VERSION to the selected SDK's version. build.sh and
# assemble.sh must pass identical flags, or `--show-bin-path` names a different
# build directory.
#
# The `swiftbuild` backend is required: the `native` backend dispatches
# multi-arch builds to xcbuild, which (as of Swift 6.3) fails to resolve the
# XCStringsCompilerPlugin build-tool plugin ("Unable to resolve build file ...
# PACKAGE-TARGET"). That backend also writes the deployment target into
# LC_BUILD_VERSION's `sdk` field instead of the real SDK version, and macOS 26+
# gates the modern window appearance on that field (>= 26), so a 14.0 `sdk`
# forces the legacy, washed-out appearance. Overriding `platform_version`
# records minos MIN_MACOS but the real SDK. The linker applies minos
# unconditionally, so MIN_MACOS must match Package.swift and Info.plist
# (meta.py verify-plist asserts this) or the binary would claim to run on an
# older macOS than it was compiled for.
release_build_flags() {
  local arch="${1:-universal}"
  local min_macos
  local -a arch_flags
  case "$arch" in
    ""|universal) arch_flags=(--arch arm64 --arch x86_64) ;;
    arm64) arch_flags=(--arch arm64) ;;
    x86_64) arch_flags=(--arch x86_64) ;;
    *) die "unsupported release architecture: $arch (expected arm64, x86_64, or universal)" ;;
  esac
  min_macos="$(release_conf MIN_MACOS)"
  MACOS_SDK_VERSION="$(xcrun --show-sdk-version --sdk macosx)" \
    || die "xcrun cannot report the macOS SDK version"
  [[ -n "$MACOS_SDK_VERSION" ]] || die "xcrun reported an empty macOS SDK version"
  RELEASE_BUILD_FLAGS=(--build-system swiftbuild "${arch_flags[@]}"
    -Xlinker -platform_version -Xlinker macos -Xlinker "$min_macos" -Xlinker "$MACOS_SDK_VERSION")
}

find_sparkle_framework() {
  local bin_path="$1" candidate
  for candidate in \
    "$bin_path/Sparkle.framework" \
    "$bin_path/PackageFrameworks/Sparkle.framework" \
    "$bin_path/../PackageFrameworks/Sparkle.framework"; do
    if [[ -d "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  die "could not find Sparkle.framework under $bin_path"
}

find_sqlcipher_framework() {
  local bin_path="$1" candidate
  for candidate in \
    "$bin_path/SQLCipher.framework" \
    "$bin_path/PackageFrameworks/SQLCipher.framework" \
    "$bin_path/../PackageFrameworks/SQLCipher.framework" \
    ".build/artifacts/sqlcipher.swift/SQLCipher/SQLCipher.xcframework/macos-arm64_x86_64/SQLCipher.framework"; do
    if [[ -d "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  die "could not find SQLCipher.framework under $bin_path"
}

# release_require_darwin: the packaging scripts drive macOS-only tools.
release_require_darwin() {
  [[ "$(uname -s)" == "Darwin" ]] || die "${0##*/} must run on macOS"
}

release_py() {
  local venv_python="${UV_PROJECT_ENVIRONMENT:-$RELEASE_DIR/.venv}/bin/python"
  if [[ -x "$venv_python" ]]; then
    "$venv_python" "$@"
  else
    uv run --quiet --locked --project "$RELEASE_DIR" python "$@"
  fi
}
