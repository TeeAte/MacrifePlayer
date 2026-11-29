"""Reproduce the 16-frame NV12 held-out sequence from the repository's frozen HDMI sample."""
import argparse
import json
from pathlib import Path

import numpy as np

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("source", type=Path, help="Directory containing source-0.nv12 and its JSON metadata")
parser.add_argument("output", type=Path, help="Destination for source-{0..15}.nv12 and JSON")
args = parser.parse_args()
metadata = json.loads((args.source / "source-0.json").read_text())
width, height = metadata["width"], metadata["height"]
assert (width, height) == (1920, 1080)
if args.source.resolve() == args.output.resolve():
    parser.error("Choose a separate output directory to retain the capture.")
args.output.mkdir(parents=True, exist_ok=True)
data = np.fromfile(args.source / "source-0.nv12", np.uint8)
split = width * height
planes = [data[:split].reshape(height, width), data[split:].reshape(height // 2, width // 2, 2)]
for tick in range(16):
    with (args.output / f"source-{tick}.nv12").open("wb") as stream:
        for scale, source in zip((1, 2), planes):
            rows, columns = source.shape[:2]
            y = np.clip(np.arange(rows) - 2 * tick // scale, 0, rows - 1)
            x = np.clip(np.arange(columns) - 6 * tick // scale, 0, columns - 1)
            frame = source[y[:, None], x]
            frame[:100 // scale] = source[:100 // scale]
            left = (650 - 8 * tick) // scale
            frame[300 // scale:480 // scale, left:left + 220 // scale] = source[100 // scale:280 // scale, 300 // scale:520 // scale]
            frame.tofile(stream)
    (args.output / f"source-{tick}.json").write_text(json.dumps(dict(metadata, pts=metadata["pts"] + tick / 60)))
