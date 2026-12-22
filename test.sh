#!/bin/zsh
set -eu
cd "${0:A:h}"
# 直接编译算法文件，不再从 main.swift 按类名截取源码。
test_dir=$(mktemp -d /tmp/long-screenshot-tests.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
cp Tests/StitchTests.swift "$test_dir/main.swift"
# 保留断言，避免优化模式关闭 assert 后出现假通过。
swiftc -Onone -D STITCH_TESTS -module-cache-path /tmp/long-screenshot-module-cache Sources/ImageStitcher.swift Sources/StitchSession.swift Sources/CaptureSession.swift Sources/AutoScrollPacer.swift Sources/Log.swift "$test_dir/main.swift" -o "$test_dir/check"
"$test_dir/check" "$@"
