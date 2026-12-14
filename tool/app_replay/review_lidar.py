"""Local review only. Frames may show people. Never feed target positions back to the detector."""

import argparse
import csv
from pathlib import Path
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw

from evaluate_lidar import LOG, SAMPLES, read, write_csv
from export_lidar import INPUTS, ROOT, digest, read_png
from walk_geometry import DEFAULT_CAPTURES, load_odometry, read_walks, walk_stem


def patch_heights(archive, f, size, anchor):
    """Check the full-resolution, high-confidence returns near each reference point."""
    prefix, _ = load_odometry(archive)
    i = f["frame"]
    depth = read_png(archive, f"{prefix}depth/{i:06d}.png", {"I;16", "I;16B"}) / 1000
    confidence = read_png(archive, f"{prefix}confidence/{i:06d}.png", {"L"})
    y, x = np.indices(depth.shape)
    fx, fy, cx, cy = f["intrinsics"]
    u = ((x + .5) * size[0] / depth.shape[1] - .5 - cx) / fx
    v = ((y + .5) * size[1] / depth.shape[0] - .5 - cy) / fy
    pose = np.array(f["pose"]).reshape(4, 4, order="F")
    points = np.stack([u * depth, -v * depth, -depth, np.ones_like(depth)], axis=-1) @ pose.T
    heights = points[:, :, 1] - pose[1, 3] + f["floor_m"]
    keep = (depth > 0) & (confidence == 2)
    result = {}
    for name, (wx, wz) in (("patch", f["low_xzr"][:2]), ("reference", anchor)):
        near = keep & (np.abs(points[:, :, 0] - wx) <= .15) & (np.abs(points[:, :, 2] - wz) <= .15)
        result[name + "_pixels"] = int(near.sum())
        result[name + "_height_p90_m"] = round(float(np.percentile(heights[near], 90)), 3) if near.any() else None
    return result


def mark(draw, f, size, point, color):
    """Project the floor point and 15 cm above it onto the upright review image."""
    pose = np.array(f["pose"]).reshape(4, 4, order="F")
    fx, fy, cx, cy = f["intrinsics"]
    line = []
    for h in (0, .15):
        x, y, z, _ = np.linalg.solve(pose, [point[0], pose[1, 3] - f["floor_m"] + h, point[1], 1])
        if z >= 0:
            return
        line.append(((1 - (fy * y / z + cy + .5) / size[1]) * 180, (fx * x / -z + cx + .5) / size[0] * 240))
    draw.line(line, fill=color, width=2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    args = parser.parse_args()
    hashes = read(ROOT / "summary.json")["provenance"]
    if digest(LOG) != hashes["log"] or digest(SAMPLES) != hashes["samples"]:
        raise ValueError("Run evaluate_lidar.py on the current comparison first")
    walks = {w["id"]: w for w in read_walks()["walks"]}
    packets = {w["walk"]: w for w in read(SAMPLES)["walks"]}
    groups = {}
    with (ROOT / "warnings.csv").open(encoding="utf-8") as file:
        for e in csv.DictReader(file):
            groups.setdefault((e["walk"], int(e["decision_frame"])), []).append(e)
    checks = []
    sheet = Image.new("RGB", (6 * 190, ((len(groups) + 5) // 6) * 290))
    for index, ((name, frame), events) in enumerate(sorted(groups.items())):
        walk, packet = walks[name], packets[name]
        sample = packet["frames"][frame // 6]
        if sample["frame"] != frame or packet["sha256"] != walk["sha256"]:
            raise ValueError("Wrong review frame")
        with (INPUTS / (walk_stem(name) + ".y8")).open("rb") as file:
            file.seek(frame // 6 * 640 * 480)
            raw = Image.frombytes("L", (640, 480), file.read(640 * 480))
        image = raw.transpose(Image.Transpose.ROTATE_270).resize((180, 240)).convert("RGB")
        size = packet["native_size"]
        if sample["floor_m"] and walk.get("target"):
            anchor = walk["target"]["xz"]
            mark(ImageDraw.Draw(image), sample, size, anchor, "cyan")
            if sample["low_xzr"]:
                mark(ImageDraw.Draw(image), sample, size, sample["low_xzr"][:2], "red")
                if any(e["stream"] == "path_low" and e["source"] == "lidar" for e in events):
                    path = args.captures / walk["archive"]
                    if digest(path) != walk["sha256"]:
                        raise ValueError("Archive hash changed")
                    with ZipFile(path) as z:
                        checks.append({"walk": name, "frame": frame, **patch_heights(z, sample, size, anchor)})
        x, y = index % 6 * 190, index // 6 * 290
        sheet.paste(image, (x, y))
        codes = {"camera": "C", "lidar": "L", "combined": "B", "path_low": "P", "lidar_rgb_rate": "F"}
        streams = " ".join(codes[e["stream"]] for e in events)
        label = f"{name.split('/')[0]}  frame {frame}\n{name.split('/')[1][:28]}\n{streams}"
        ImageDraw.Draw(sheet).multiline_text((x, y + 240), label, fill="white")
    sheet.save(ROOT / "review.png")
    if checks:
        write_csv("patches.csv", checks)
    print(f"{len(groups)} distinct request frames, {len(checks)} travel-checked LiDAR requests")


if __name__ == "__main__":
    main()
