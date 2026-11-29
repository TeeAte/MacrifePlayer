"""Compare actual drawable presentation and audio-clock events with the first release."""
import bisect
import gzip
import importlib.util
import json
import math
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parent
BASE = ROOT.with_name("whiplash-round1-20261129")
spec = importlib.util.spec_from_file_location("round_one", BASE / "analyze.py")
baseline = importlib.util.module_from_spec(spec)
spec.loader.exec_module(baseline)


def read_events(directory, label):
    path = directory / (label + ".json")
    if path.is_file():
        return json.loads(path.read_bytes())
    with gzip.open(path.with_suffix(".json.gz"), "rt") as stream:
        return json.load(stream)


def interaction_samples(events, source_pts):
    first = next(r for r in events if r["name"] == "open")
    shown = sorted((r for r in events if r["name"] == "present" and r["time"] > 0), key=lambda r: r["time"])
    submits = {baseline.key(r): r for r in events if r["name"] == "submit"}
    requests = [r for r in events if r["name"] == "seek"]
    generations = [r for r in events if r["name"] == "seekGeneration"]
    points = [(first["time"], shown[0]["generation"], 0)]
    for index, req in enumerate(requests):
        end = requests[index + 1]["time"] if index + 1 < len(requests) else math.inf
        gen = next((r["generation"] for r in generations if req["time"] <= r["time"] < end), None)
        points.append((req["time"], gen, req["pts"]))
    result = []
    for index, (start, gen, target) in enumerate(points):
        end = points[index + 1][0] if index + 1 < len(points) else math.inf
        pictures = [r for r in shown if r["generation"] == gen and start <= r["time"] < end]
        target_frame = next((r for r in pictures if abs(r["pts"] - target) <= 1 / 24), None)
        sync = None
        for picture in pictures:
            submission = submits[baseline.key(picture)]
            audio = submission.get("value")
            if audio is not None and abs(audio + picture["time"] - submission["time"] - picture["pts"]) <= 1 / 24:
                sync = picture
                break
        cover = next((r for r in events if r["name"] == "seekCover" and r["generation"] == gen), None)
        def delay(r):
            return round((r["time"] - start) * 1000, 2) if r else None
        source = source_pts[max(0, bisect.bisect_right(source_pts, target) - 1)]
        result.append({
            "targetPTS": target, "firstVisibleMs": delay(pictures[0]) if pictures else None,
            "firstTargetMs": delay(target_frame), "firstSyncedMs": delay(sync),
            "coveringFramePTS": cover["pts"] if cover else None, "referenceFramePTS": source,
            "coverMatchesFile": abs(cover["pts"] - source) < 1e-5 if cover else None,
            "clockOrFrameRegression": any(b["pts"] + 1e-6 < a["pts"] for a, b in zip(pictures,pictures[1:])),
            "oldGenerationAfterFirstNew": sum(r["generation"] != gen and pictures[0]["time"] < r["time"] < end
                                              for r in shown) if pictures else None,
        })
    return result


def main():
    source_pts = sorted(json.loads((ROOT / "source-pts.json").read_bytes()))
    result = {}
    for directory, name in [(BASE, "before"), (ROOT, "after")]:
        data = {}
        for mode in ("x2", "fps60", "seek"):
            for iteration in range(1, 4):
                label = f"{mode}-{iteration}"
                if not any((directory / (label + suffix)).exists() for suffix in (".json", ".json.gz")):
                    continue
                events = read_events(directory, label)
                metrics = baseline.trace_metrics(events, 60 if mode == "fps60" else 48)
                log = (directory / (label + ".log")).read_text()
                if "overflow 0" not in log:
                    raise ValueError(f"Incomplete trace in {label}")
                metrics.update(baseline.resource_metrics(log))
                metrics["positions"] = interaction_samples(events, source_pts)
                data[label] = metrics
        result[name] = data
    (ROOT / "comparison.json").write_text(json.dumps(result, indent=2) + "\n")
    for name, data in result.items():
        for mode in ("x2", "fps60", "seek"):
            group = [v for k,v in data.items() if k.startswith(mode+"-")]
            if not group:
                continue
            positions = [p for row in group for p in (row["positions"][1:] if mode=="seek" else row["positions"][:1])]
            print(name, mode, len(group), "positions",len(positions))
            for metric in ("firstVisibleMs", "firstTargetMs", "firstSyncedMs"):
                valid = [p[metric] for p in positions if p[metric] is not None]
                if valid:
                    print(metric, len(valid), median(valid), baseline.percentile(valid,95))
            if mode!="seek":
                print([(v["segmentPresentedFPS"], v["segmentFrameIntervalMs"]["p95"],
                        round(sum(v["segmentRefillDurationsMs"])/1000,2),
                        v["segmentAbsAVMs"]["p95"]) for v in group])


if __name__ == "__main__":
    main()
