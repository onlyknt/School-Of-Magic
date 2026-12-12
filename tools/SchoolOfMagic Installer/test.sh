#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Build artifacts (module cache records absolute paths) stay outside the source tree.
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/schoolofmagic-tests.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT
mkdir -p "$BUILD_DIR/module-cache" "$BUILD_DIR/bin"

# Keep the test entry point separate from NUPStudioApp.swift: a module has one @main.
mapfile=()
while IFS= read -r file; do mapfile+=("$file"); done < <(find Sources -name '*.swift' ! -name 'NUPStudioApp.swift' -print)
swiftc -parse-as-library -warnings-as-errors -module-cache-path "$BUILD_DIR/module-cache" \
    "${mapfile[@]}" Tests/AppStateTests.swift -o "$BUILD_DIR/bin/AppStateTests"

# Bound a stalled async test instead of leaving an orphaned process.
"$BUILD_DIR/bin/AppStateTests" &
test_pid=$!
(
    sleep 30
    kill "$test_pid" 2>/dev/null || true
) &
watchdog_pid=$!
set +e
wait "$test_pid"
status=$?
set -e
kill "$watchdog_pid" 2>/dev/null || true
wait "$watchdog_pid" 2>/dev/null || true
if [ "$status" -ne 0 ]; then
    echo "Tests failed or timed out (status $status)"
    exit "$status"
fi
