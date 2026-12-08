"""Walk geometry shared by the app replay exporter and the target derivation.

Everything here is computed from a Stray Scanner archive's odometry: phone position, heading and the
accelerometer reading the Android app would see. The formulas copy the app where the app has one:

- accelerometer axes and pitch: lib/services/orientation_service.dart (pitch = atan2(|ay|, az));
- orientation smoothing (0.8 / 0.2) and the crop for a pitch: the same file;
- motion: the recorded walking speed, because the recordings carry no raw IMU stream for the app's
  FallDetector classifier.
"""

import json
import math
from pathlib import Path
import sys

import numpy as np

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO / "tool" / "research_capture"))

from prepare_stray_replay import read_odometry  # noqa: E402  (frozen; read-only use)
from replay_stray_warnings import camera_calibration_and_rotation  # noqa: E402  (frozen; read-only use)

WALKS = HERE / "walks.json"
DEFAULT_CAPTURES = Path.home() / "Desktop" / "BagdarCaptures"
GRAVITY = 9.81

# lib/services/orientation_service.dart
CROP_MIN, CROP_MID, CROP_MAX = 0.20, 0.40, 0.55
PITCH_LOW, PITCH_HIGH = 30.0, 60.0
# The app listens to the accelerometer every 60 ms (accelerometerEventStream samplingPeriod).
SENSOR_PERIOD_US = 60_000

# A walker moving faster than this over the last second counts as walking.
WALKING_SPEED_MPS = 0.3
SPEED_WINDOW_US = 1_000_000


def read_walks(path=WALKS):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    walks = data["walks"]
    ids = [walk["id"] for walk in walks]
    if len(set(ids)) != len(ids):
        raise ValueError("walk ids must be unique")
    for walk in walks:
        if walk.get("split") != "dev":
            raise ValueError(f"{walk['id']}: only dev walks may be used to tune the app")
        if walk.get("kind") not in ("empty", "beside", "ahead"):
            raise ValueError(f"{walk['id']}: kind must be empty, beside or ahead")
    return data


def walk_stem(walk_id):
    return walk_id.replace("/", "__")


def crop_top_for_pitch(pitch):
    """OrientationService.cropTopFracForPitch."""
    if not math.isfinite(pitch):
        return CROP_MID
    if pitch <= PITCH_LOW:
        return CROP_MIN
    if pitch >= PITCH_HIGH:
        return CROP_MAX
    return CROP_MIN + (CROP_MAX - CROP_MIN) * (pitch - PITCH_LOW) / (PITCH_HIGH - PITCH_LOW)


def accelerometer(pose):
    """The Android accelerometer reading (m/s^2) of a portrait phone at rest in this pose.

    The exported quaternion maps native camera right/down/forward to ARKit world (y up). The back
    camera's native image is the upright portrait image turned 90 degrees, so in Android device axes
    (x right, y up, z out of the screen) the reading is up * g with
    x = -up_native_down, y = -up_native_right, z = -up_native_forward.
    """
    up = camera_calibration_and_rotation(pose)[1][1]
    return (-up[1] * GRAVITY, -up[0] * GRAVITY, -up[2] * GRAVITY)


def raw_pitch_roll(ax, ay, az):
    """OrientationService: pitch = atan2(|y|, z), roll = atan2(x, z), in degrees."""
    return math.degrees(math.atan2(abs(ay), az)), math.degrees(math.atan2(ax, az))


class SmoothedOrientation:
    """OrientationService's first-sample and 0.8 / 0.2 (pitch), 0.85 / 0.15 (roll) smoothing."""

    def __init__(self):
        self.pitch = 0.0
        self.roll = 0.0
        self._first = True

    def add(self, ax, ay, az):
        pitch, roll = raw_pitch_roll(ax, ay, az)
        if self._first:
            self.pitch, self.roll, self._first = pitch, roll, False
        else:
            self.pitch = self.pitch * 0.8 + pitch * 0.2
            self.roll = self.roll * 0.85 + roll * 0.15


def positions_xz(poses):
    xz = np.array([[float(p["x"]), float(p["z"])] for p in poses])
    if not np.isfinite(xz).all():
        raise ValueError("invalid camera position")
    return xz


def heading_xz(pose):
    """Horizontal unit vector of the camera's optical axis in ARKit world x/z, or None if vertical."""
    forward = camera_calibration_and_rotation(pose)[1][:, 2]
    flat = np.array([forward[0], forward[2]])
    norm = np.linalg.norm(flat)
    return None if norm < 0.1 else flat / norm


def walking_flags(times_us, xz):
    """Per frame: did the phone move faster than WALKING_SPEED_MPS over the previous second?"""
    flags = []
    start = 0
    for index, now in enumerate(times_us):
        while times_us[start] < now - SPEED_WINDOW_US:
            start += 1
        span_s = (now - times_us[start]) / 1e6
        moved = float(np.linalg.norm(xz[index] - xz[start]))
        flags.append(span_s >= 0.5 and moved / span_s > WALKING_SPEED_MPS)
    return flags


def frame_times_us(poses):
    times = [round(float(p["timestamp"]) * 1e6) for p in poses]
    first = times[0]
    times = [t - first for t in times]
    if any(b <= a for a, b in zip(times, times[1:])):
        raise ValueError("odometry timestamps must increase")
    return times


def load_odometry(archive):
    """(prefix, poses) from a Stray Scanner ZipFile, using the frozen research reader."""
    return read_odometry(archive)
