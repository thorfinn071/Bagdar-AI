"""Suggest the evaluation window of a long free walk from the recorded iPhone pose.

The window covers steady walking: from the first moment the lens moves faster than the threshold to the
last such moment. It uses only the Stray Scanner odometry, never warning decisions, so it can be fixed
before the replay. Times are integer nanoseconds from the first captured frame, like the journal.
"""

import argparse
import json
import math
from pathlib import Path
from zipfile import ZipFile

from prepare_stray_replay import read_odometry


NS_PER_SECOND = 1_000_000_000
STILL_M = 0.02  # pose jitter while standing stays well below this


def horizontal_track(rows):
    """Return (elapsed_ns, x, z) per frame. ARKit world +y points up, so walking happens in x/z."""
    if not rows:
        raise ValueError("odometry.csv has no frames")
    first = float(rows[0]["timestamp"])
    track = []
    for row in rows:
        elapsed = round((float(row["timestamp"]) - first) * NS_PER_SECOND)
        point = (elapsed, float(row["x"]), float(row["z"]))
        if not all(math.isfinite(value) for value in point[1:]):
            raise ValueError(f"non-finite pose at frame {row['frame']}")
        if track and elapsed <= track[-1][0]:
            raise ValueError(f"timestamps do not increase at frame {row['frame']}")
        track.append(point)
    return track


def speeds(track, span_ns):
    """Speed over the preceding span for each frame, or None until a full span is available."""
    result = []
    back = 0
    for time_ns, x, z in track:
        while back + 1 < len(track) and track[back + 1][0] <= time_ns - span_ns:
            back += 1
        past_ns, past_x, past_z = track[back]
        if time_ns - past_ns < span_ns:
            result.append(None)
        else:
            result.append(math.hypot(x - past_x, z - past_z) * NS_PER_SECOND / (time_ns - past_ns))
    return result


def displacement(a, b):
    return math.hypot(a[1] - b[1], a[2] - b[2])


def walk_window(track, min_speed_mps, span_ns, max_pause_ns, still_m=STILL_M):
    rates = speeds(track, span_ns)
    moving = [index for index, rate in enumerate(rates) if rate is not None and rate >= min_speed_mps]
    if not moving:
        raise ValueError(f"the lens never moved faster than {min_speed_mps} m/s")
    first, last = moving[0], moving[-1]
    # A speed sample describes the span before it. Inside that span, the walk starts at the last frame
    # still within still_m of the span's first position and ends at the first frame of the final position.
    base = max(index for index in range(first + 1) if track[index][0] <= track[first][0] - span_ns)
    start = base
    while start + 1 < first and displacement(track[start + 1], track[base]) <= still_m:
        start += 1
    end = last
    while end - 1 > first and displacement(track[end - 1], track[last]) <= still_m:
        end -= 1
    start_ns, end_ns = track[start][0], track[end][0]
    pauses = []
    pause_start = None
    for index in range(first, last + 1):
        slow = rates[index] < min_speed_mps
        if slow and pause_start is None:
            pause_start = track[index][0]
        elif not slow and pause_start is not None:
            if track[index][0] - pause_start > max_pause_ns:
                pauses.append([pause_start, track[index][0]])
            pause_start = None
    path = sum(
        math.hypot(b[1] - a[1], b[2] - a[2])
        for a, b in zip(track, track[1:])
        if start_ns <= a[0] and b[0] <= end_ns
    )
    duration_s = (end_ns - start_ns) / NS_PER_SECOND
    return {
        "start_ns": start_ns,
        "end_ns": end_ns,
        "duration_s": duration_s,
        "path_m": path,
        "mean_speed_mps": path / duration_s if duration_s else None,
        "pauses_ns": pauses,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archives", type=Path, nargs="+")
    parser.add_argument("--min-speed-mps", type=float, default=0.30)
    parser.add_argument("--span-ms", type=int, default=500)
    parser.add_argument("--max-pause-ms", type=int, default=1000)
    args = parser.parse_args()
    if args.min_speed_mps <= 0 or args.span_ms <= 0 or args.max_pause_ms < 0:
        parser.error("speed and span must be positive, pause nonnegative")
    report = {
        "method": "iPhone pose movement window",
        "min_speed_mps": args.min_speed_mps,
        "span_ms": args.span_ms,
        "archives": {},
    }
    try:
        for path in args.archives:
            with ZipFile(path) as archive:
                _, rows = read_odometry(archive)
            report["archives"][path.name] = walk_window(
                horizontal_track(rows), args.min_speed_mps, args.span_ms * 1_000_000, args.max_pause_ms * 1_000_000,
            )
    except (KeyError, OSError, ValueError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
