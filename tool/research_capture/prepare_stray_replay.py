"""Cache full MiDaS maps for a verified Stray Scanner model-comparison run."""

import argparse
import csv
from contextlib import closing
import hashlib
import io
import json
from pathlib import Path
import re
import sys
from zipfile import ZipFile

import numpy as np
from PIL import Image, __version__ as pillow_version

from analyze_stray_scanner import MAX_METADATA_BYTES, archive_file

ROOT = Path(__file__).resolve().parents[2]
MAP_SIZE = 256


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_odometry(archive):
    matches = [name for name in archive.namelist() if re.fullmatch(r"(?:[\w-]+/)?odometry\.csv", name)]
    if len(matches) != 1:
        raise ValueError("Expected exactly one odometry.csv")
    entry = archive_file(archive, matches[0], MAX_METADATA_BYTES)
    data = archive.read(entry).decode("utf-8-sig")
    return matches[0].removesuffix("odometry.csv"), list(csv.DictReader(io.StringIO(data), skipinitialspace=True))


def prepare_scene(path, scene, net, blobs, infer, rgb_frames, rotation, output):
    archive_digest = sha(path)
    if archive_digest != scene["archiveSha256"]:
        raise ValueError(f"Archive digest differs from the comparison report: {path.name}")
    width, height = scene["rgbSize"]
    expected = scene["frames"]
    if len(expected) != scene["frameCount"]:
        raise ValueError("Comparison report frame count mismatch")
    maps = np.empty((len(expected), MAP_SIZE, MAP_SIZE), dtype="<f4")
    with ZipFile(path) as archive:
        prefix, odometry = read_odometry(archive)
        with closing(rgb_frames(archive, prefix, width, height)) as frames:
            for index, (meta, row, pixels) in enumerate(zip(odometry, expected, frames, strict=True)):
                if (int(meta["frame"]) != index or row["frame"] != index
                        or hashlib.sha256(pixels).hexdigest() != row["rgbNativeSha256"]):
                    raise ValueError(f"Frame identity mismatch at {path.name}:{index}")
                rgb = Image.frombytes("RGB", (width, height), pixels)
                if rotation == 90:
                    rgb = rgb.transpose(Image.Transpose.ROTATE_270)
                if index == scene["previewFrame"]:
                    preview = rgb.copy()
                    preview.thumbnail((360, 480), Image.Resampling.BILINEAR)
                ys = np.arange(MAP_SIZE) * rgb.height // MAP_SIZE
                xs = np.arange(MAP_SIZE) * rgb.width // MAP_SIZE
                pixels = np.asarray(rgb)[ys[:, None], xs[None, :]]
                maps[index] = infer(net, *blobs, pixels.astype(np.float32) / 255)
                if (index + 1) % 100 == 0 or index + 1 == len(expected):
                    print(f"{path.name}: {index + 1}/{len(expected)} MiDaS maps", flush=True)
    maps_path = output.with_suffix(".npz")
    preview_path = output.with_suffix(".png")
    np.savez_compressed(maps_path, inverse_depth=maps)
    preview.save(preview_path)
    return {"archiveSha256": archive_digest, "frameCount": len(expected),
            "mapFile": maps_path.name, "mapSha256": sha(maps_path),
            "previewFile": preview_path.name, "previewSha256": sha(preview_path),
            "previewFrame": scene["previewFrame"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--empty", type=Path, required=True)
    parser.add_argument("--obstacle", type=Path, required=True)
    parser.add_argument("--model-report", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()

    import ncnn
    from compare_stray_models import BIN, PARAM, infer, ncnn_blob_names, rgb_frames

    report = json.loads(args.model_report.read_text(encoding="utf-8"))
    if report["schemaVersion"] != 1 or report["rotationClockwiseDegrees"] not in (0, 90):
        raise ValueError("Unsupported model report")
    for path, digest in report["toolSha256"].items():
        if sha(ROOT / path) != digest:
            raise ValueError(f"Model comparison tool has changed: {path}")
    model = report["midas"]["artifact"]
    if {"param": sha(PARAM), "bin": sha(BIN)} != model["artifactSha256"]:
        raise ValueError("MiDaS model digest mismatch")
    net = ncnn.Net()
    net.opt.num_threads = report["midas"]["threads"]
    net.opt.use_vulkan_compute = False
    if net.load_param(str(PARAM)) or net.load_model(str(BIN)):
        raise RuntimeError("MiDaS model load failed")
    blobs = ncnn_blob_names(PARAM)
    if blobs != (report["midas"]["inputBlob"], report["midas"]["outputBlob"]):
        raise ValueError("MiDaS blob mismatch")
    args.output_dir.mkdir()
    results = {}
    for key, path in (("empty", args.empty), ("obstacle", args.obstacle)):
        results[key] = prepare_scene(path, report[key], net, blobs, infer, rgb_frames,
                                     report["rotationClockwiseDegrees"], args.output_dir / key)
    receipt = {"schemaVersion": 1, "modelReportSha256": sha(args.model_report),
               "toolSha256": sha(Path(__file__)), "artifact": model,
               "input": report["midas"]["preprocess"], "shapePerFrame": [MAP_SIZE, MAP_SIZE],
               "mapEncoding": "NPZ inverse_depth[frame,y,x], little-endian float32",
               "runtime": {"python": sys.version.split()[0], "numpy": np.__version__,
                           "ncnn": ncnn.__version__, "pillow": pillow_version}, "scenes": results}
    (args.output_dir / "manifest.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {args.output_dir.resolve()}")


if __name__ == "__main__":
    main()
