#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /private/tmp/macrife-vt-flow-tests.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -O -module-cache-path /private/tmp/macrife-vt-modules \
    Playback/VideoDecoder.swift Playback/LiveCapturePipeline.swift Playback/Packed422GPUConverter.swift \
    Playback/AppleLowLatencyInterpolator.swift Playback/VTOpticalFlowInterpolator.swift \
    Tests/VTOpticalFlowTests.swift -o "$test_dir/test"
"$test_dir/test" "$@"
