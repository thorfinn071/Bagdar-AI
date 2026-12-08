"""Turn the dev Stray Scanner walks into the inputs the app's own code sees on a phone.

For every walk in walks.json this writes, into --output (default output/app-replay/inputs):

- `<stem>.json`: the accelerometer stream (one reading per 60 ms, the app's sampling period), and
  per camera frame the time, the walking flag, the distance to the object (`ahead` walks), the
  YOLO detections and, on depth frames, the MiDaS crop and pitch;
- `<stem>.y8`: per camera frame, the luma plane in the camera's native (landscape) orientation,
  LUMA_SIZE pixels, as the YUV frame the app gets from the camera plugin;
- `<stem>.f32`: per depth frame, raw MiDaS output, 256 x 256 float32 little endian.

Camera frames are every CAMERA_STEP-th recording frame (60 fps / 6 = 10 Hz, about YOLO's rate on a
phone); every DEPTH_EVERY-th camera frame is also a depth frame (5 Hz). The models are the app's:
YOLO (assets/yolov8n_int8.tflite, confidence 0.35 as kDetConfThreshold) through the frozen research
detector, and MiDaS small NCNN on the upright frame with the top crop the app picks for the pitch
(lib/models/ncnn_depth_contract.dart, lib/services/orientation_service.dart). The pitch comes from
the same smoothing the app applies to the same accelerometer stream, so the Dart replay asks for
exactly this crop; it checks that and fails if not.

Known differences from a phone: iPhone frames instead of an Android camera, laptop NCNN and
TFLite, and no native capture or inference delay.

    $env:PYTHONPATH = (Resolve-Path 'scratch/stray-second-deps').Path   # NCNN and TFLite, if not installed
    python -B tool/app_replay/export_inputs.py
"""

import argparse
from contextlib import closing
from hashlib import file_digest
import json
from pathlib import Path
import sys
import time
from zipfile import ZipFile

import numpy as np
from PIL import Image

from walk_geometry import (
    DEFAULT_CAPTURES, REPO, SENSOR_PERIOD_US, WALKS, SmoothedOrientation, accelerometer, crop_top_for_pitch,
    frame_times_us, load_odometry, positions_xz, read_walks, walk_stem, walking_flags,
)

sys.path.insert(0, str(REPO / "tool" / "model_benchmark"))
# Frozen research helpers, imported read-only.
from analyze_stray_scanner import inspect_video  # noqa: E402
from compare_stray_models import detect, rgb_frames  # noqa: E402
from evaluate_blender_detectors import MODEL_MANIFEST, Detector  # noqa: E402
from generate_context_ncnn_depth import BIN, PARAM, infer, ncnn_blob_names  # noqa: E402

import ncnn  # noqa: E402

FORMAT = "bagdar-app-replay-inputs-v1"
CAMERA_STEP = 6
DEPTH_EVERY = 2
MAP_SIZE = 256
LUMA_SIZE = (640, 480)  # native landscape, like a 4:3 camera stream
SENSOR_ROTATION_DEG = 90  # Stray rgb.mp4 is the sensor image; upright = turned 90 degrees clockwise
YOLO_ASSET = REPO / "assets" / "yolov8n_int8.tflite"
DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "inputs"


def sha256(path):
    with Path(path).open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def load_models():
    controls = {item["modelId"]: item for item in json.loads(MODEL_MANIFEST.read_text())["controls"]}
    yolo = controls["yolov8n-int8-control-416"]
    if yolo["artifactSha256"] != sha256(YOLO_ASSET):
        raise SystemExit("the research YOLO control is not the app's assets/yolov8n_int8.tflite")
    detector = Detector(yolo, "tflite")
    labels = (REPO / "assets" / "labels.txt").read_text().splitlines()
    net = ncnn.Net()
    net.opt.use_vulkan_compute = False
    net.opt.num_threads = 4
    if net.load_param(str(PARAM)) != 0 or net.load_model(str(BIN)) != 0:
        raise SystemExit("cannot load MiDaS NCNN")
    fingerprints = {"yolo": yolo["artifactSha256"], "midas_param": sha256(PARAM), "midas_bin": sha256(BIN),
                    "labels": sha256(REPO / "assets" / "labels.txt")}
    return detector, labels, net, ncnn_blob_names(PARAM), fingerprints


def midas_input(upright, crop):
    """Drop the top `crop` of the upright frame and nearest-stretch to 256 x 256, RGB in [0, 1]."""
    height, width = upright.shape[:2]
    top = min(int(height * crop), height - 1)
    ys = top + np.arange(MAP_SIZE) * (height - top) // MAP_SIZE
    xs = np.arange(MAP_SIZE) * width // MAP_SIZE
    return upright[ys[:, None], xs[None, :]].astype(np.float32) / 255


def native_luma(native):
    luma = native.astype(np.float32) @ np.array([0.299, 0.587, 0.114], dtype=np.float32)
    image = Image.fromarray(luma.round().clip(0, 255).astype(np.uint8), mode="L")
    return np.asarray(image.resize(LUMA_SIZE, Image.Resampling.BOX))


def sensor_stream(times_us, poses):
    """One accelerometer reading per SENSOR_PERIOD_US from the latest pose at or before that time."""
    events, index = [], 0
    for t in range(0, times_us[-1] + 1, SENSOR_PERIOD_US):
        while index + 1 < len(times_us) and times_us[index + 1] <= t:
            index += 1
        events.append([t, *(round(v, 5) for v in accelerometer(poses[index]))])
    return events


def export_walk(walk, captures, output, models):
    detector, labels, net, blobs, fingerprints = models
    path = captures / walk["archive"]
    if sha256(path) != walk["sha256"]:
        raise SystemExit(f"{walk['id']}: archive differs from walks.json")
    stem = walk_stem(walk["id"])
    target = np.array(walk["target"]["xz"]) if walk["kind"] == "ahead" else None
    frames, depth_count = [], 0
    with ZipFile(path) as archive, (output / f"{stem}.y8").open("wb") as luma_out, \
            (output / f"{stem}.f32").open("wb") as depth_out:
        prefix, poses = load_odometry(archive)
        if len(poses) != walk["frames"]:
            raise SystemExit(f"{walk['id']}: frame count differs from walks.json")
        times = frame_times_us(poses)
        xz = positions_xz(poses)
        walking = walking_flags(times, xz)
        sensor = sensor_stream(times, poses)
        orientation, next_event = SmoothedOrientation(), 0
        _, size, _ = inspect_video(archive, prefix + "rgb.mp4")
        with closing(rgb_frames(archive, prefix, *size)) as video:
            for index, pixels in enumerate(video):
                if index % CAMERA_STEP:
                    continue
                while next_event < len(sensor) and sensor[next_event][0] <= times[index]:
                    orientation.add(*sensor[next_event][1:])
                    next_event += 1
                native = np.frombuffer(pixels, dtype=np.uint8).reshape(size[1], size[0], 3)
                upright_image = Image.fromarray(native).transpose(Image.Transpose.ROTATE_270)
                luma_out.write(native_luma(native).tobytes())
                row = {
                    "frame": index,
                    "t_us": times[index],
                    "walking": walking[index],
                    "target_m": None if target is None else round(float(np.linalg.norm(xz[index] - target)), 3),
                    "detections": [[d["label"], round(d["score"], 4), *(round(v, 5) for v in d["uprightBoxNormalized"])]
                                   for d in detect(detector, upright_image, labels)],
                }
                if (len(frames) % DEPTH_EVERY) == 0:
                    crop = crop_top_for_pitch(orientation.pitch)
                    raw = infer(net, *blobs, midas_input(np.asarray(upright_image), crop))
                    depth_out.write(np.asarray(raw, dtype="<f4").tobytes())
                    row.update(depth=depth_count, crop=crop, pitch=orientation.pitch)
                    depth_count += 1
                frames.append(row)
    meta = {
        "format": FORMAT,
        "walk": walk["id"],
        "sha256": walk["sha256"],
        "kind": walk["kind"],
        "native_size": list(size),
        "luma_size": list(LUMA_SIZE),
        "sensor_rotation_deg": SENSOR_ROTATION_DEG,
        "map_size": MAP_SIZE,
        "camera_step": CAMERA_STEP,
        "depth_every": DEPTH_EVERY,
        "models": fingerprints,
        "sensor": sensor,
        "frames": frames,
        "depth_frames": depth_count,
    }
    (output / f"{stem}.json").write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
    return len(frames), depth_count


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--walks", type=Path, default=WALKS)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--only", nargs="*", default=[], help="export walks whose id contains one of these")
    parser.add_argument("--force", action="store_true", help="export again even if the walk's JSON exists")
    args = parser.parse_args()

    walks = read_walks(args.walks)["walks"]
    args.output.mkdir(parents=True, exist_ok=True)
    models = load_models()
    for walk in walks:
        if args.only and not any(token in walk["id"] for token in args.only):
            continue
        if (args.output / f"{walk_stem(walk['id'])}.json").exists() and not args.force:
            continue
        started = time.time()
        camera, depth = export_walk(walk, args.captures, args.output, models)
        print(f"{walk['id']}: {camera} camera frames, {depth} depth frames, {time.time() - started:.0f} s", flush=True)


if __name__ == "__main__":
    main()
