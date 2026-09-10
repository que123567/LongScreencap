#!/bin/zsh
set -eu
cd "${0:A:h}"
benchmark_dir=$(mktemp -d /tmp/long-screenshot-benchmark.XXXXXX)
trap 'rm -rf "$benchmark_dir"' EXIT
cp Benchmarks/StitchBenchmark.swift "$benchmark_dir/main.swift"
# Match the app's release optimization. precondition remains enabled under -O.
# Optional source argument permits comparing a saved baseline with current code.
swiftc -O -module-cache-path /tmp/long-screenshot-module-cache "${1:-Sources/ImageStitcher.swift}" "$benchmark_dir/main.swift" -o "$benchmark_dir/check"
"$benchmark_dir/check"
