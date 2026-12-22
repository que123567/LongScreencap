#!/bin/zsh
set -eu
cd "${0:A:h}"
bench_dir=$(mktemp -d /tmp/long-screenshot-pace-bench.XXXXXX)
trap 'rm -rf "$bench_dir"' EXIT
cp Benchmarks/AutoScrollPaceBenchmark.swift "$bench_dir/main.swift"
swiftc -O -module-cache-path /tmp/long-screenshot-module-cache \
    Sources/ImageStitcher.swift \
    Sources/StitchSession.swift \
    Sources/CaptureSession.swift \
    Sources/AutoScrollPacer.swift \
    Sources/Log.swift \
    "$bench_dir/main.swift" \
    -o "$bench_dir/pace-bench"
"$bench_dir/pace-bench" "$@"
