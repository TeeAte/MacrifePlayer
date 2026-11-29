# ODF-VFI integration

Official repository: https://github.com/Jun-Rex/OpenDuckFrame
Pinned commit: `944ee933832e76a08f3b8348e634e6a15e6d44fa`.

The unchanged official derivation script, production specification and canonical
four-stage contract are preserved here, with their hashes in UPSTREAM.json and
the upstream MIT license. Reproduce the packaged weights with
`python3 Tools/derive_odf_vfi.py` from the project root. The official derivation
verifies the original RIFE4.25 input hash and the complete frozen output hash.
The resulting file is 11,124,664 bytes, SHA256
`729ea555016da98e207bc4570e0be81dddbbd37302f7330c89696da798fba22d`.

This is the first four stages of RIFE4.25: channels192/128/96/64,
scales16/8/4/2, accumulated mask, 128 tensors. There is no block4 and no retraining.
The inference library accepts this exact version2 graph contract and retains
legacy version1 loading. The application additionally verifies the frozen weight
hash before creating a session.

The backend reuses the existing source-resolution Swift/Metal streaming runtime;
it does not embed OpenDuckFrame's UI, screen capture, adaptive buffering or
presentation clock. The source-resolution warp uses this application's FP32
sampling/blend correction. Thus the weight bytes are the official evaluated
candidate, while runtime output is not claimed bit-identical to OpenDuckFrame.
Both file and capture pipelines have independent ODF sessions and settings.
Low tiers192p through1440p are available; default256p. Only SDR2X is native;
unsupported formats/rates or failures use the existing CoreML RIFE fallback.

Validation and relative speed/edge-error measurements are stored at
`output/odf-vfi-20261118/` in the application root. No current USB capture card
was present during this integration. Saved real capture frames were replayed;
model-stage costs are not USB-to-screen latency. Four stages were faster but
had slightly higher stable-edge error than five-stage RifeMetal Fast in this
short comparison. This backend is a performance alternative, not a proven
quality improvement.
