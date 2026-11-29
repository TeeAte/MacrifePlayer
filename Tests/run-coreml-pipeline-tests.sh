#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /private/tmp/macrife-coreml-pipeline.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
app="$test_dir/PipelineTests.app"
mkdir -p "$app/Contents/MacOS"
ln -s "$PWD/Macrife Player.app/Contents/Resources" "$app/Contents/Resources"
xcrun swiftc -O -module-cache-path "$test_dir/modules" \
    Playback/PlayerOptions.swift Playback/UI/L10n.swift Playback/UI/PlaybackSettings.swift Playback/App/DevFlag.swift \
    MacrifePlayer/Anime4K/Anime4KPresetID.swift Playback/LiveCapturePipeline.swift Playback/VideoDecoder.swift \
    Playback/ModelPackageManager.swift Playback/RIFEMetalKernels.swift \
    "${MP_COREML_ENGINE_SOURCE:-Playback/CoreMLRIFEEngine.swift}" \
    Tests/CoreMLPipelineTests.swift -o "$app/Contents/MacOS/PipelineTests"
"$app/Contents/MacOS/PipelineTests" "$@"
