#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

skip_bundle=0
run_native_drop=0
ci=0
for arg in "$@"; do
    case "$arg" in
        --skip-bundle) skip_bundle=1 ;;
        --native-drop) run_native_drop=1 ;;
        --ci) ci=1 ;;
        -h|--help)
            echo "Usage: ./scripts/check.sh [--skip-bundle] [--native-drop] [--ci]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

echo "==> 1/5 Rust fmt & clippy"
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings

echo "==> 2/5 Rust tests"
rust_test_cmd=(cargo test --workspace --locked)
if [ "$ci" -eq 1 ]; then
    # Skip the 10k-item latency stress test on shared CI runners; keep it in local checks.
    rust_test_cmd+=(-- --skip median_search_latency_in_ten_thousand_mixed_items)
fi
/usr/bin/python3 - "${PASTE_RUST_TEST_TIMEOUT_SECONDS:-300}" "${rust_test_cmd[@]}" <<'PY'
import os
import signal
import subprocess
import sys
from contextlib import suppress

try:
    timeout = int(sys.argv[1])
    if timeout <= 0:
        raise ValueError
except ValueError:
    sys.exit("PASTE_RUST_TEST_TIMEOUT_SECONDS must be a positive integer")

cmd = sys.argv[2:]
if not cmd:
    sys.exit("Missing Rust test command")

# Cargo launches separate test binaries. Stop the whole process group on timeout.
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
with subprocess.Popen(cmd, start_new_session=True) as tests:
    try:
        status = tests.wait(timeout=timeout)
        sys.exit(status if status >= 0 else 128 - status)
    except subprocess.TimeoutExpired:
        print(f"Rust tests timed out after {timeout}s ({' '.join(cmd)}).", file=sys.stderr)
        sys.exit(124)
    except KeyboardInterrupt:
        sys.exit(130)
    finally:
        if tests.returncode is None:
            with suppress(ProcessLookupError):
                os.killpg(tests.pid, signal.SIGKILL)
PY

echo "==> 3/5 Build macOS UniFFI bindings"
./scripts/build-macos-ffi.sh

echo "==> 4/5 Swift build & tests"
# AppKit fixtures share the process's event loop and keyboard focus.
swift_tests=(--no-parallel)
if [ "$ci" -eq 1 ]; then
    # Keep these tests in the default local suite. CI has no reliable foreground session.
    desktop=$(grep -E '^[[:alnum:]_]+$' scripts/macos-desktop-tests.txt | paste -sd '|' -)
    test -n "$desktop"
    echo "Desktop-only Swift tests: $desktop"
    swift_tests+=(--skip "/($desktop)\\(")
fi
(cd apps/macos && swift build && swift test "${swift_tests[@]}")

if [ "$run_native_drop" -eq 1 ]; then
    echo "==> 4b/5 Native desktop drag-drop test"
    PASTE_NATIVE_DROP_TEST=1 swift test --package-path apps/macos --filter NativeDropTests
else
    echo "note: skipped NativeDropTests (run with --native-drop on an unlocked macOS GUI session)"
fi

if [ "$skip_bundle" -eq 0 ]; then
    echo "==> 5/5 Build & strictly verify dist/Plio.app"
    if [ "$ci" -eq 1 ] && [ -z "${PLIO_CODESIGN_IDENTITY:-}" ]; then
        ./scripts/build-macos-app.sh --adhoc
    else
        ./scripts/build-macos-app.sh
    fi
    codesign --verify --strict --verbose dist/Plio.app
else
    echo "==> 5/5 Skipped dist/Plio.app bundle (--skip-bundle)"
fi

echo "All checks passed."
