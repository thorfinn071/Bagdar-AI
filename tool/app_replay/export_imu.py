"""Export each dev walk's recorded IMU as the Android app would read it, for the H-07 shadow.

The app replay's main inputs (export_inputs.py) carry only an accelerometer synthesised from the
pose, so the app's pitch matches the exported MiDaS crop. The approach-flag prototype (H-07) needs
what a phone's sensors really report while walking: gravity plus the walker's own bounce, and the
gyroscope. Stray Scanner records both in imu.csv (iPhone, about 100 Hz, accelerometer in g,
gyroscope in rad/s). This writes, per walk, `<stem>.json` into --output (default
output/app-replay/imu):

- `imu`: rows [t_us, ax, ay, az, gx, gy, gz]. Time is on the replay clock (microseconds since the
  walk's first odometry frame, as in export_inputs.py). The accelerometer is in m/s^2 with the
  Android sign: an iPhone reports -1 g along the direction a phone at rest is pulled, Android
  reports +9.81 m/s^2 against it, so a = -9.81 * a_ios. Both platforms use the same device axes
  (x right, y up, z out of the screen) and right-handed gyroscope rates, so those pass unchanged.
- `scoring_only.speed_mps`: per replay camera frame, [t_us, speed], the phone's horizontal speed
  over the previous second from odometry (the same window as the walking flag). The app cannot
  know this. The replay uses it only for the labelled true-speed oracle, and the scorer to check
  the IMU speed bound.

    python -B tool/app_replay/export_imu.py     # a few seconds a walk
"""

import argparse
from hashlib import file_digest
import json
from pathlib import Path
from zipfile import ZipFile

import numpy as np

from walk_geometry import (
    DEFAULT_CAPTURES, GRAVITY, REPO, SPEED_WINDOW_US, WALKS, frame_times_us, load_odometry, positions_xz,
    read_walks, walk_stem,
)

FORMAT = "bagdar-app-replay-imu-v1"
CAMERA_STEP = 6  # export_inputs.CAMERA_STEP: the replay's camera frames
DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "imu"


def read_imu_csv(text):
    """Rows of Stray Scanner imu.csv: timestamp (s), a_x, a_y, a_z (g), alpha_x, alpha_y, alpha_z (rad/s)."""
    rows = []
    for line in text.splitlines()[1:]:
        if not line.strip():
            continue
        values = [float(v) for v in line.split(",")[:7]]
        if len(values) != 7 or not all(np.isfinite(values)):
            raise ValueError(f"bad imu.csv row: {line!r}")
        rows.append(values)
    if not rows:
        raise ValueError("imu.csv has no rows")
    return np.array(rows)


def android_rows(imu, first_pose_s):
    """([t_us, ax, ay, az (m/s^2, Android sign), gx, gy, gz (rad/s)] on the replay clock, dropped).

    A row whose timestamp repeats the previous row's is dropped (one walk has one), as the app's
    sensor consumers ignore a sample that is not newer; `dropped` counts them. Going back in time
    is an error.
    """
    t_us = np.round((imu[:, 0] - first_pose_s) * 1e6).astype(np.int64)
    if np.any(np.diff(t_us) < 0):
        raise ValueError("imu.csv timestamps go back in time")
    keep = np.concatenate(([True], np.diff(t_us) > 0))
    accel = -GRAVITY * imu[:, 1:4]
    rows = [[int(t), *(round(float(v), 5) for v in (*a, *g))]
            for t, a, g in zip(t_us[keep], accel[keep], imu[keep, 4:7])]
    return rows, int((~keep).sum())


def speeds(times_us, xz, step=CAMERA_STEP):
    """[t_us, horizontal speed over the previous second] for every step-th frame (0 until 0.5 s of history)."""
    out, start = [], 0
    for index, now in enumerate(times_us):
        while times_us[start] < now - SPEED_WINDOW_US:
            start += 1
        if index % step:
            continue
        span_s = (now - times_us[start]) / 1e6
        speed = float(np.linalg.norm(xz[index] - xz[start])) / span_s if span_s >= 0.5 else 0.0
        out.append([int(now), round(speed, 4)])
    return out


def sha256(path):
    with Path(path).open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def export_walk(walk, captures, output):
    path = captures / walk["archive"]
    if sha256(path) != walk["sha256"]:
        raise SystemExit(f"{walk['id']}: archive differs from walks.json")
    with ZipFile(path) as archive:
        prefix, poses = load_odometry(archive)
        imu = read_imu_csv(archive.read(prefix + "imu.csv").decode("utf-8"))
    if len(poses) != walk["frames"]:
        raise SystemExit(f"{walk['id']}: frame count differs from walks.json")
    times = frame_times_us(poses)
    rows, dropped = android_rows(imu, float(poses[0]["timestamp"]))
    meta = {
        "format": FORMAT,
        "walk": walk["id"],
        "sha256": walk["sha256"],
        "units": "t_us replay clock; accelerometer m/s^2 Android sign; gyroscope rad/s; Android device axes",
        "dropped_duplicate_rows": dropped,
        "imu": rows,
        "scoring_only": {"speed_mps": speeds(times, positions_xz(poses))},
    }
    (output / f"{walk_stem(walk['id'])}.json").write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
    return len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--walks", type=Path, default=WALKS)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    for walk in read_walks(args.walks)["walks"]:
        count = export_walk(walk, args.captures, args.output)
        print(f"{walk['id']}: {count} IMU rows", flush=True)


if __name__ == "__main__":
    main()
