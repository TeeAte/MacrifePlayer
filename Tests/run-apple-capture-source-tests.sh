#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /private/tmp/macrife-apple-source.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -O -module-cache-path "$test_dir/modules" \
    Playback/VideoDecoder.swift Playback/LiveCapturePipeline.swift Playback/Packed422GPUConverter.swift \
    Playback/AppleLowLatencyInterpolator.swift Tests/AppleCaptureSourceResolutionTests.swift -o "$test_dir/test"
"$test_dir/test" "${1:-output/capture-text-live-20261117/player-source}" "${2:-output/capture-text-live-20261117/native-replay}"
