"""Recompute per-run playback metrics from the adjacent logs and drawable events."""
import gzip
import json
import math
import re
from collections import defaultdict
from datetime import datetime
from pathlib import Path
from statistics import median


ROOT = Path(__file__).resolve().parent
SEGMENT = (3, 15)
MODES = {"off": 24, "x2": 48, "fps60": 60}


def percentile(values, percent):
    if values:
        return round(sorted(values)[math.ceil(len(values) * percent / 100) - 1], 3)


def distribution(values):
    return {f"p{q}": percentile(values, q) for q in (50, 95, 99)}


def key(row):
    return row["generation"], row["sequence"]


def resource_metrics(log):
    # CPU is getrusage process CPU-seconds per wall second, scaled by 100.
    timed = re.findall(r"\[CPU\] ([\d.]+)% .*?足迹 ([\d.]+) MB .*?时钟 ([\d.]+)s", log)
    cpu = [float(load) for load, _, pts in timed if SEGMENT[0] <= float(pts) < SEGMENT[1]]
    footprint = [float(size) for _, size, _ in timed]
    # Each percent is a backwards-looking interval average. Prorate only
    # sampling intervals that cross a media-time boundary.
    cpu_seconds = 0.0
    prev = None
    for stamp, load, pts in re.findall(
        r"(?m)^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) .*?\[CPU\] ([\d.]+)% [^\n]+?时钟 ([\d.]+)s", log
    ):
        wall, pts = datetime.fromisoformat(stamp), float(pts)
        if prev is not None:
            previous_wall, previous_pts = prev
            if pts == previous_pts:
                part = float(SEGMENT[0] <= pts < SEGMENT[1])
            elif pts > previous_pts:
                overlap = max(0.0, min(pts, SEGMENT[1]) - max(previous_pts, SEGMENT[0]))
                part = overlap / (pts - previous_pts)
            else:
                part = 0.0
            cpu_seconds += (wall - previous_wall).total_seconds() * float(load) / 100 * part
        prev = wall, pts
    panel = re.findall(r"已解码 (\d+)\s+已上屏 (\d+)\s+丢帧 (\d+)", log)
    return {
        "segmentCpuPct": round(median(cpu), 2) if cpu else None,
        "estimatedSegmentCPUSeconds": round(cpu_seconds, 3) if cpu else None,
        "peakSampledFootprintMB": max(footprint, default=None),
        "panelDecodeSelectDrop": list(map(int, panel[-1])) if panel else None,
    }


def read_trace(stem):
    path = ROOT / (stem + ".json")
    if path.exists():
        return json.loads(path.read_bytes())
    path = path.with_suffix(".json.gz")
    if path.exists():
        with gzip.open(path, "rt") as stream:
            return json.load(stream)


def analyze_seeks(events, shown):
    responses = []
    requests = events["seek"]
    for index, request in enumerate(requests):
        start = request["time"]
        end = requests[index + 1]["time"] if index + 1 < len(requests) else math.inf
        generation = next((row["generation"] for row in events["seekGeneration"]
                           if start <= row["time"] < end), None)
        frames = [row for row in shown if row["generation"] == generation and start <= row["time"] < end]
        target = request["pts"]
        hit = next((row for row in frames if abs(row["pts"] - target) <= 1 / 24), None)
        responses.append({
            "targetPTS": target,
            "firstNewMs": round(1000 * (frames[0]["time"] - start), 2) if frames else None,
            "firstNewOffsetMs": round(1000 * (frames[0]["pts"] - target), 2) if frames else None,
            "targetFrameMs": round(1000 * (hit["time"] - start), 2) if hit else None,
        })
    return responses


def trace_metrics(raw, target):
    events = defaultdict(list)
    for event in raw:
        events[event["name"]].append(event)
    confirmed = sorted((row for row in events["present"] if row["time"] > 0), key=lambda r: r["time"])
    shown = []
    for row in confirmed:
        if not shown or key(shown[-1]) != key(row):
            shown.append(row)
    if not shown:
        raise ValueError("No confirmed drawable presentation")
    opened = events["open"][0]["time"]
    first = shown[0]
    generation = first["generation"]
    def in_segment(row):
        # The 60 Hz scheduler accumulates floating-point steps; a grid tick at
        # exactly 3 s can be represented as 2.9999999999999942.
        return row["generation"] == generation and SEGMENT[0] - 1e-7 <= row["pts"] < SEGMENT[1] - 1e-7

    frames = [row for row in shown if in_segment(row)]
    frame_keys = {key(row) for row in frames}
    selected = {key(row): row for row in events["select"]}
    submissions = {key(row): row for row in events["submit"]}
    # Whiplash has no subtitles and the window stays fixed. Validate that using
    # the last submit per sequence is unambiguous for this experiment.
    if len(submissions) != len(events["submit"]):
        raise ValueError("Redrawn content requires matching individual drawable submissions")
    refresh = next((row["value"] for row in events["displayMaximumHz"]), 0)
    tick = 1 / refresh if refresh else None

    def audio_offset_ms(frame):
        submission = submissions[key(frame)]
        audio_pts = submission.get("value")
        if audio_pts is not None:
            return (audio_pts + frame["time"] - submission["time"] - frame["pts"]) * 1000

    synced = next((r for r in shown if r["generation"] == generation and audio_offset_ms(r) is not None
                   and abs(audio_offset_ms(r)) <= 1000 / 24), None)

    def first_ms(name):
        rows = events[name]
        return round(1000 * (rows[0]["time"] - opened), 2) if rows else None

    def elapsed_ms(a, b):
        return round(1000 * (a["time"] - b["time"]), 2)

    def stage_ms(begin, end):
        if not frames:
            return distribution([])
        starts = {key(row): row["time"] for row in events[begin]}
        intervals = [1000 * (row["time"] - starts[key(row)]) for row in events[end]
                     if key(row) in starts and row["generation"] == generation
                     and frames[0]["time"] <= row["time"] <= frames[-1]["time"]]
        return distribution(intervals)

    refills = []
    segment_refills = []
    for row in events["refill"]:
        ready = next((r for r in events["ready"] if r["generation"] == row["generation"]
                      and r["time"] >= row["time"]), None)
        refills.append(elapsed_ms(ready, row) if ready else None)
        if frames and row["generation"] == generation:
            start = max(frames[0]["time"], row["time"])
            end = min(frames[-1]["time"], ready["time"] if ready else math.inf)
            if start < end:
                segment_refills.append(round(1000 * (end - start), 2))
    pairs = list(zip(frames, frames[1:]))
    intervals = [elapsed_ms(b, a) for a, b in pairs]
    gaps = [b["pts"] - a["pts"] for a, b in pairs]
    # Natural non-integer cadence can use either adjacent refresh multiple.
    # A half-refresh allowance tolerates timestamp noise before classing a miss.
    late = sum(interval / 1000 > (math.ceil(gap / tick - 0.001) + 0.5) * tick
               for interval, gap in zip(intervals, gaps)) if tick else None
    observed = frames[-1]["time"] - frames[0]["time"] if len(frames) > 1 else 0
    unconfirmed = [r for r in events["present"] if r["time"] <= 0]
    return {
        "eventCount": len(raw),
        "openToFirstPresentMs": elapsed_ms(first, events["open"][0]),
        "openToFirstSyncMs": elapsed_ms(synced, events["open"][0]) if synced else None,
        "firstPresentedPTS": first["pts"],
        "openToFirstDecodedMs": first_ms("decoded"),
        "openToFirstJobMs": first_ms("job"),
        "openToBufferReadyMs": first_ms("ready"),
        "sourceProbeMs": elapsed_ms(events["probeEnd"][0], events["probeStart"][0]),
        "displayMaximumHz": refresh,
        "drawablePixels": [next((r["value"] for r in events[n]), None)
                           for n in ("drawableWidth", "drawableHeight")],
        "sampledPTS": [frames[0]["pts"], frames[-1]["pts"]] if frames else [],
        "segmentFrames": len(frames),
        "segmentDecoded": sum(map(in_segment, events["decoded"])),
        "segmentOutputReady": sum(map(in_segment, events["outputReady"])),
        "segmentSelected": sum(map(in_segment, events["select"])),
        "segmentSubmitted": sum(map(in_segment, events["submit"])),
        "segmentPresentedFPS": round((len(frames) - 1) / observed, 2) if observed else None,
        "segmentFrameIntervalMs": distribution(intervals),
        "segmentSelectionIntervalMs": distribution([elapsed_ms(selected[key(b)], selected[key(a)])
                                                    for a, b in pairs]),
        "segmentMaxIntervalMs": max(intervals, default=None),
        "segmentLateDisplayIntervals": late,
        "segmentMissingTargetTicks": sum(max(0, round(gap * target) - 1) for gap in gaps),
        "segmentInterpolatedFrames": int(sum(selected[key(row)]["value"] for row in frames)),
        "segmentUnconfirmedCallbacks": sum(map(in_segment, unconfirmed)),
        "segmentAbsAVMs": distribution([abs(audio_offset_ms(row)) for row in frames
                                        if audio_offset_ms(row) is not None]),
        "segmentRenderGPUMs": distribution([r["value"] * 1000 for r in events["renderGPU"]
                                            if key(r) in frame_keys and r["value"] > 0]),
        "segmentSelectToPresentMs": distribution([elapsed_ms(r, selected[key(r)]) for r in frames]),
        "segmentPacketWaitMs": stage_ms("videoPacket", "decodeStart"),
        "segmentDecodeMs": stage_ms("decodeStart", "decodeEnd"),
        "segmentWorkerWaitMs": stage_ms("job", "workerStart"),
        "segmentWorkerRunMs": stage_ms("workerStart", "workerEnd"),
        "wholeRunUnconfirmedCallbacks": len(unconfirmed),
        "wholeRunRepeatPresentations": len(confirmed) - len(shown),
        "wholeRunSelected": len(selected),
        "wholeRunSubmitted": len(events["submit"]),
        "wholeRunConfirmed": len(confirmed),
        "segmentRefillDurationsMs": segment_refills,
        "refillDurationsMs": refills,
        "seeks": analyze_seeks(events, shown),
    }


def main():
    summary = {}
    for path in sorted(ROOT.glob("*.log")):
        if not re.fullmatch(r"(off|x2|fps60|control|warm|seek)-\d+|pilot", path.stem):
            continue
        log = path.read_text(errors="replace")
        metrics = resource_metrics(log)
        if (raw := read_trace(path.stem)) is not None:
            if "overflow 0" not in log:
                raise ValueError(f"Incomplete trace in {path.name}")
            mode = path.stem.split("-")[0]
            metrics.update(trace_metrics(raw, MODES.get(mode, 48)))
        summary[path.stem] = metrics
    (ROOT / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
