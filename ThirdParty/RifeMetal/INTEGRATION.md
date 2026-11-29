# Macrife Player embedding

Source: https://github.com/cinemore/rife-metal

Pinned revision: `f18852ddb72f5706ddbeb3333b80643a63634222`.
Archive and bundled weight SHA-256 are recorded in `UPSTREAM.json`.

The original package manifest is preserved in `Package.upstream.swift`.
The embedding manifest builds only the two library targets and the upstream
Metal shader plugin. The CLI, test targets and swift-argument-parser dependency
are omitted. The RIFE 4.25 weights are unchanged. Local inference and output-kernel changes are documented below.
License and weight attribution are also copied into the app resource bundle.

`Playback/RifeMetalFastInterpolator.swift` owns a persistent `.fast` `RifeStream`.
The application converts incoming SDR frames to BGRA, caches encoder features
through the stream API, converts generated midframes back to source-sized NV12,
and passes original frames through unchanged. Only 2X is enabled in this adapter;
unsupported formats, ratios or runtime failures return to Core ML RIFE.

The independent profile `macrife.interpolation.rifemetal.fast.flowResolution`
stores the inference-grid budget, defaulting to 1080p. Original input and output
remain source-sized. The adapter supplies an explicit divisor in increments of
1/64; padding to 64*divisor ensures a model grid aligned to 64. The selected
budget is not multiplied by Fast's default quarter-resolution reduction.
For 1080p sources, 576p maps to 1024x576 and 720p to 1280x768. Diagnostics show
the actual aligned dimensions.
Numeric precision is fixed to FP16 and no ineffective precision control is shown.

Seek, stop, capture cadence changes, long input gaps, backend switches and
interpolation off/on transitions clear cached frame history. Failures are cached
per source/configuration until the playback session resets to avoid repeatedly
attempting a broken model on each capture frame.

Validation on 2026-11-16: Release arm64 Xcode build succeeded; embedded weight
hash, Metal library, notices and deep/strict code signature checks passed.
Nine settings groups and sixteen capture timing/queue regressions passed.
These are not model inference or capture-performance tests. Sustained frame
rate, image quality, conversion overhead and end-to-end latency remain unmeasured.

### Source-detail correction, 2026-11-17

The earlier adapter applied the Fast factor a second time: its 576p selection
actually inferred at 256x192. Corrected explicit budgets now correspond to the
RIFE 4.26 grid convention. This increases computation; it is not a free speedup.
Final full-resolution source warping uses explicit float32 bilinear weights,
and final sigmoid/blending uses float32 arithmetic before half/output storage,
following the application's RIFE 4.26 source-size synthesis path. Internal
feature warps and FP16 network weights remain unchanged. No ROI, text detector,
stationary-pixel replacement, or image sharpening was introduced. The weights
remain 4.25; this is not a conversion to 4.26.

Actual capture-frame replay, source identity, static fine-detail and genuine
motion-midpoint results are recorded in `output/rifemetal-flicker-20261117/`
at the application root. End-to-end latency is not inferred from replay timing.
