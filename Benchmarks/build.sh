#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .work/performance/temp .work/macos/module-cache
export TMPDIR="$PWD/.work/performance/temp"
source macOS/compiler-flags.sh
sources=()
collect_swift_sources macOS/Sources/Core
nice -n 15 xcrun swiftc "${swift_flags[@]}" "${release_flags[@]}" -target "$(uname -m)-apple-macos13.0" \
    "${sources[@]}" macOS/Sources/{ClipboardAccess,SystemAccess}.swift Benchmarks/HistoryBenchmark.swift \
    -o ".work/performance/${1:-history}"
