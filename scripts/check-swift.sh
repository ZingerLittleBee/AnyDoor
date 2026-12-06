#!/bin/bash
# Shared local/CI Swift build warning gate and test entry point.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"
build_only=0
skip_build=0
allow_mismatch=0
clean_build=0
test_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build-only) build_only=1 ;;
    --skip-build) skip_build=1 ;;
    --allow-toolchain-mismatch) allow_mismatch=1 ;;
    --clean-build) clean_build=1 ;;
    --help)
      echo 'Usage: scripts/check-swift.sh [--build-only|--skip-build] [--clean-build] [--allow-toolchain-mismatch] [-- <swift test arguments>]'
      exit 0 ;;
    --) shift; test_args=("$@"); break ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
if [[ "$build_only" -eq 1 && "$skip_build" -eq 1 ]]; then
  echo '--build-only and --skip-build are mutually exclusive' >&2
  exit 2
fi
if [[ "$skip_build" -eq 1 && "$clean_build" -eq 1 ]]; then
  echo '--skip-build and --clean-build are mutually exclusive' >&2
  exit 2
fi

# CI owns the pin. Select it per process; never change global xcode-select.
pin_file=.github/macos-toolchain.env
ci_xcode="$(sed -n 's/^XCODE_APP=//p' "$pin_file" 2>/dev/null || true)"
ci_build="$(sed -n 's/^XCODE_BUILD=//p' "$pin_file" 2>/dev/null || true)"
if [[ -z "$ci_xcode" || -z "$ci_build" ]]; then
  echo "The CI Xcode pin (XCODE_APP, XCODE_BUILD) is missing from $pin_file" >&2
  exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d "$ci_xcode/Contents/Developer" ]]; then
  export DEVELOPER_DIR="$ci_xcode/Contents/Developer"
fi
active_developer="${DEVELOPER_DIR:-$(xcode-select -p)}"
# The pin is the Xcode build, not its install path: /Applications/Xcode.app
# holding the pinned build is the same compiler as the runner's versioned path.
active_build="$(python3 - "$active_developer/../version.plist" <<'PY'
import plistlib
import sys

try:
    with open(sys.argv[1], "rb") as handle:
        print(plistlib.load(handle).get("ProductBuildVersion", ""))
except (OSError, plistlib.InvalidFileException):
    print("")
PY
)"
if [[ "$active_build" != "$ci_build" ]]; then
  echo "CI toolchain: $ci_xcode (build $ci_build)" >&2
  echo "Active toolchain: $active_developer (build ${active_build:-unknown})" >&2
  if [[ "$allow_mismatch" -ne 1 ]]; then
    echo 'Install/select the CI-pinned Xcode, or explicitly pass --allow-toolchain-mismatch for local evidence only.' >&2
    exit 1
  fi
  echo 'Toolchain mismatch accepted explicitly; this run does not establish CI compiler compatibility.' >&2
fi
for override in TOOLCHAINS SWIFT_EXEC SWIFT_DRIVER_SWIFT_FRONTEND_EXEC; do
  if [[ -n "${!override:-}" ]]; then
    echo "Unset $override for this lane; it uses the selected Xcode's default Swift compiler." >&2
    exit 1
  fi
done
swift_compiler="$active_developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
if [[ ! -x "$swift_compiler" ]]; then
  echo "The selected Xcode has no executable default Swift compiler: $swift_compiler" >&2
  exit 1
fi
"$swift_compiler" --version

# These opt-in tests can touch the live history or run release benchmarks.
# Keep the ordinary lane identical to CI, with those opt-ins unset.
for flag in CLIPBOARD_HISTORY_REMOVE_GUI_FIXTURE CLIPBOARD_HISTORY_RELEASE_ACCEPTANCE CLIPBOARD_HISTORY_GUI_FIXTURE CLIPBOARD_HISTORY_GUI_MIGRATION ANYDOOR_RUN_INTERACTIVE_KEYCHAIN_ACL; do
  if [[ "${!flag:-}" == 1 ]]; then
    echo "$flag=1 is outside the ordinary check lane; run the documented acceptance command separately." >&2
    exit 1
  fi
done

if [[ "$clean_build" -eq 1 ]]; then
  "$swift_compiler" package clean
fi
if [[ "$skip_build" -ne 1 ]]; then
  mkdir -p .build/anydoor-check
  build_log=.build/anydoor-check/build.log
  "$swift_compiler" build --build-tests 2>&1 | tee "$build_log"
  python3 - "$build_log" "$repo_root" <<'PY'
import re
import sys
from pathlib import Path

log_path, root = sys.argv[1:]
diagnostic = re.compile(
    re.escape(root) + r"/(?:Sources|Tests|Plugins)/.+:\d+:\d+: warning: "
)
warnings = sorted({
    line for line in Path(log_path).read_text().splitlines()
    if diagnostic.match(re.sub(r"\x1b\[[0-9;]*m", "", line))
})
if warnings:
    print("\n".join(warnings))
    print("First-party build warnings must be resolved.", file=sys.stderr)
    sys.exit(1)
PY
fi
if [[ "$build_only" -ne 1 ]]; then
  if [[ ${#test_args[@]} -gt 0 ]]; then
    "$swift_compiler" test --skip-build "${test_args[@]}"
  else
    cpu_count="$(sysctl -n hw.logicalcpu 2>/dev/null || echo 1)"
    default_shards="$cpu_count"
    if [[ "$default_shards" -gt 3 ]]; then
      default_shards=3
    fi
    shard_count="${ANYDOOR_TEST_SHARDS:-$default_shards}"
    if [[ ! "$shard_count" =~ ^[1-9][0-9]*$ ]]; then
      echo "ANYDOOR_TEST_SHARDS must be a positive integer, got: $shard_count" >&2
      exit 2
    fi

    xctest_bin="$active_developer/usr/bin/xctest"
    if [[ "$shard_count" -le 1 || ! -x "$xctest_bin" ]]; then
      "$swift_compiler" test --skip-build
    else
      bin_path="$("$swift_compiler" build --show-bin-path)"
      ch_bundle="$bin_path/ClipboardHistoryTests.xctest"
      if [[ ! -d "$ch_bundle" ]]; then
        "$swift_compiler" test --skip-build
      else
        shard_dir="$(mktemp -d "${TMPDIR:-/tmp}/anydoor-test-shards.XXXXXX")"
        shard_pids=()
        cleanup_shards() {
          local pid
          if [[ ${#shard_pids[@]} -gt 0 ]]; then
            for pid in "${shard_pids[@]}"; do
              kill "$pid" 2>/dev/null || true
            done
          fi
          rm -rf "$shard_dir"
        }
        trap cleanup_shards EXIT

        xctest_list="$shard_dir/xctest-list.txt"
        "$swift_compiler" test --skip-build --enable-xctest --disable-swift-testing list >"$xctest_list"

        specs_file="$shard_dir/shard-specs.txt"
        python3 - "$xctest_list" "$shard_count" "$specs_file" <<'PY'
import sys
from pathlib import Path

list_path = Path(sys.argv[1])
shard_count = int(sys.argv[2])
out_path = Path(sys.argv[3])

all_lines = [line.strip() for line in list_path.read_text().splitlines() if line.strip()]
ch_lines = [line for line in all_lines if line.startswith("ClipboardHistoryTests.")]

if not ch_lines:
    out_path.write_text("")
    sys.exit(0)

shards: list[list[str]] = [[] for _ in range(shard_count)]
other_idx = 0
for line in ch_lines:
    rest = line[len("ClipboardHistoryTests."):]
    if "/" not in rest:
        sys.exit(f"Unexpected ClipboardHistoryTests identifier format: {line}")
    suite = rest.split("/", 1)[0]
    if shard_count >= 2 and suite == "ClipboardHistoryLinkedFileTests":
        shards[0].append(line)
    elif shard_count >= 2:
        shards[1 + (other_idx % (shard_count - 1))].append(line)
        other_idx += 1
    else:
        shards[0].append(line)

non_empty = [shard for shard in shards if shard]
flattened = [item for shard in non_empty for item in shard]
if len(flattened) != len(ch_lines) or set(flattened) != set(ch_lines):
    sys.exit("Shard partitioning invariant violated")

out_path.write_text("\n".join(",".join(shard) for shard in non_empty) + "\n")
PY

        shard_specs=()
        while IFS= read -r spec_line; do
          if [[ -n "$spec_line" ]]; then
            shard_specs+=("$spec_line")
          fi
        done <"$specs_file"

        if [[ ${#shard_specs[@]} -le 1 ]]; then
          "$swift_compiler" test --skip-build
        else
          shard_logs=()
          for idx in "${!shard_specs[@]}"; do
            shard_log="$shard_dir/shard-$((idx + 1)).log"
            "$xctest_bin" -XCTest "${shard_specs[$idx]}" "$ch_bundle" >"$shard_log" 2>&1 &
            shard_pids+=("$!")
            shard_logs+=("$shard_log")
          done

          test_failed=0
          for idx in "${!shard_pids[@]}"; do
            rc=0
            wait "${shard_pids[$idx]}" || rc=$?
            echo "=== ClipboardHistoryTests shard $((idx + 1))/${#shard_pids[@]} (exit $rc) ==="
            cat "${shard_logs[$idx]}"
            if [[ "$rc" -ne 0 ]]; then
              test_failed=1
            fi
          done
          shard_pids=()

          echo "=== Non-ClipboardHistoryTests XCTest ==="
          rc=0
          "$swift_compiler" test --skip-build --enable-xctest --disable-swift-testing \
            --skip '^ClipboardHistoryTests\.' || rc=$?
          if [[ "$rc" -ne 0 ]]; then
            test_failed=1
          fi

          echo "=== Swift Testing ==="
          rc=0
          "$swift_compiler" test --skip-build --enable-swift-testing --disable-xctest || rc=$?
          if [[ "$rc" -ne 0 ]]; then
            test_failed=1
          fi

          if [[ "$test_failed" -ne 0 ]]; then
            exit 1
          fi
        fi
      fi
    fi
  fi
fi
