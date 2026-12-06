#!/usr/bin/env bash
# Build the universal (arm64 + x86_64) release products with SwiftPM.
# Unsigned and secret-free: this is the only release step that runs package
# dependency code (build plugins, macros), so it never sees signing material.
set -euo pipefail

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

usage() {
  cat <<'USAGE'
Usage: scripts/release/build.sh [--arch arm64|x86_64] [--stage-dir DIR]

Runs `swift build -c release` with the release flags from release_build_flags
(scripts/release/lib.sh). Defaults to universal (arm64 + x86_64). Uses the
selected Xcode (DEVELOPER_DIR or xcode-select); CI selects the pin first.
No signing. Follow with scripts/release/assemble.sh --out DIR.

  --arch ARCH      Build a single slice (arm64 or x86_64) instead of universal.
  --stage-dir DIR  Copy built executables (and for arm64/universal, resource
                   bundle and frameworks) into a clean DIR.
USAGE
}

ARCH="universal"
STAGE_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --arch)
      [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a value"
      case "$2" in
        arm64 | x86_64 | universal) ARCH="$2" ;;
        *) usage >&2; die "unsupported --arch: $2 (expected arm64 or x86_64)" ;;
      esac
      shift 2 ;;
    --stage-dir)
      [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a value"
      STAGE_DIR="$2"
      shift 2 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

release_require_darwin
if [[ -n "$STAGE_DIR" ]]; then
  mkdir -p "$STAGE_DIR"
  STAGE_DIR="$(cd "$STAGE_DIR" && pwd)"
fi
cd "$REPO_ROOT"
release_build_flags "$ARCH"
if [[ "$ARCH" == "universal" ]]; then
  log "swift build -c release (universal: arm64 + x86_64, minos $(release_conf MIN_MACOS), sdk $MACOS_SDK_VERSION)"
else
  log "swift build -c release ($ARCH, minos $(release_conf MIN_MACOS), sdk $MACOS_SDK_VERSION)"
fi
swift build -c release "${RELEASE_BUILD_FLAGS[@]}"

if [[ -n "$STAGE_DIR" ]]; then
  rm -rf "$STAGE_DIR"
  mkdir -p "$STAGE_DIR"
  BIN_PATH="$(swift build --show-bin-path -c release "${RELEASE_BUILD_FLAGS[@]}")"
  [[ -d "$BIN_PATH" ]] || die "release products directory does not exist: $BIN_PATH"
  BIN_PATH="$(cd "$BIN_PATH" && pwd)"
  for executable in AnyDoor AnyDoorHostsHelper; do
    [[ -f "$BIN_PATH/$executable" ]] || die "missing $BIN_PATH/$executable"
    cp "$BIN_PATH/$executable" "$STAGE_DIR/$executable"
  done
  if [[ "$ARCH" != "x86_64" ]]; then
    RESOURCE_BUNDLE="$BIN_PATH/AnyDoor_AnyDoor.bundle"
    [[ -d "$RESOURCE_BUNDLE" ]] || die "missing resource bundle at $RESOURCE_BUNDLE"
    ditto "$RESOURCE_BUNDLE" "$STAGE_DIR/AnyDoor_AnyDoor.bundle"
    SPARKLE_FW="$(find_sparkle_framework "$BIN_PATH")"
    ditto "$SPARKLE_FW" "$STAGE_DIR/Sparkle.framework"
    SQLCIPHER_FW="$(find_sqlcipher_framework "$BIN_PATH")"
    ditto "$SQLCIPHER_FW" "$STAGE_DIR/SQLCipher.framework"
  fi
  log "Staged $ARCH products → $STAGE_DIR"
fi
