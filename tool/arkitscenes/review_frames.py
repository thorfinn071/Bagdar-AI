"""Contact sheets of the camera image behind each finding, for checking by eye. Dev only.

Fetches single 640 x 480 images from the remote archives. Output shows the inside of real homes:
keep it under output/ and do not publish it.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import io
import json
from pathlib import Path
import sys
from zipfile import ZipFile

REPO = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(Path(__file__).parent), str(REPO / "tool/app_replay"), str(REPO / "tool/research_capture")]

import numpy as np
from PIL import Image, ImageDraw

import fetch_recordings as fetch
import replay_lane as replay

SHEETS = replay.OUT / "review"
CACHE = SHEETS / "images"
MAX_SKEW_S = .035


def images(video_id, fold, stamps):
    """Nearest camera image to each moment, cached on disk."""
    paths = {t: CACHE / f"{video_id}_{t:.3f}.png" for t in stamps}
    need = [t for t, p in paths.items() if not p.exists()]
    if need:
        remote = f"{fetch.ROOT}/{fold}/{video_id}/vga_wide.zip"
        with ZipFile(io.BufferedReader(fetch.Remote(remote, 1 << 20))) as z:
            infos, directory = [i for i in z.infolist() if not i.is_dir()], z.start_dir
        starts = sorted(i.header_offset for i in infos) + [directory]
        following = dict(zip(starts, starts[1:]))
        order = sorted(infos, key=lambda i: fetch.stamp(i.filename))
        times = [fetch.stamp(i.filename) for i in order]
        CACHE.mkdir(parents=True, exist_ok=True)
        for t in need:
            i = replay.nearest(times, t, MAX_SKEW_S)
            if i is not None:
                paths[t].write_bytes(fetch.member(remote, order[i], following[order[i].header_offset]))
    return {t: p for t, p in paths.items() if p.exists()}


def pixel(sample, intrinsics, xz, y):
    pose = np.array(sample["pose"]).reshape(4, 4, order="F")
    x, up, back = (np.array([xz[0], y, xz[1]]) - pose[:3, 3]) @ pose[:3, :3]
    if back >= -.1:
        return None
    fx, fy, cx, cy = intrinsics
    return 2.5 * (fx * x / -back + cx), 2.5 * (cy - fy * up / -back)


def tile(path, sample, intrinsics, title):
    image = Image.open(path).convert("RGB")
    xz = sample["low_xzr"][:2] if sample["low_xzr"] else sample["early_xz"]
    if xz and sample["floor_error_m"] is not None:
        at = pixel(sample, intrinsics, xz, sample["pose"][13] - sample["camera_height_m"] + .05)
        if at:
            draw = ImageDraw.Draw(image)
            draw.ellipse([at[0] - 14, at[1] - 14, at[0] + 14, at[1] + 14], outline=(255, 40, 40), width=4)
    image = image.transpose(Image.Transpose.ROTATE_270).resize((300, 400))
    canvas = Image.new("RGB", (300, 446), "white")
    canvas.paste(image, (0, 46))
    ImageDraw.Draw(canvas).multiline_text((4, 2), title, fill="black")
    return canvas


def sheet(name, tiles, columns=6):
    rows = -(-len(tiles) // columns)
    page = Image.new("RGB", (300 * columns, 446 * rows), "white")
    for i, t in enumerate(tiles):
        page.paste(t, (300 * (i % columns), 446 * (i // columns)))
    page.save(SHEETS / f"{name}.jpg", quality=80)


def spread(items, n):
    return items if len(items) <= n else [items[round(i * (len(items) - 1) / (n - 1))] for i in range(n)]


def runs(rows, chosen, gap=5):
    """First moment of each run of neighbouring findings."""
    found, last = [], -gap - 1
    for s in rows:
        if chosen(s):
            if s["frame"] - last > gap:
                found.append(s)
            last = s["frame"]
    return found


KINDS = {
    "low_confirmed": lambda s: s["gate"] == "lowPair",
    "false": lambda s: s["truth"] and s["truth"]["verdict"] == "false",
    "miss": lambda s: s["truth"] and s["truth"]["verdict"] == "miss",
    "wrong_floor": lambda s: s["floor_error_m"] is not None and abs(s["floor_error_m"]) > replay.WRONG_FLOOR_M,
    "early": lambda s: s["early"],
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kinds", nargs="*", default=list(KINDS))
    parser.add_argument("--per-sheet", type=int, default=18)
    args = parser.parse_args()
    recordings = json.loads((replay.OUT / "moments.json").read_text(encoding="utf-8"))
    folds = {r["video_id"]: r["fold"] for r in json.loads(fetch.MANIFEST.read_text(encoding="utf-8"))["recordings"]
             if r["split"] == "dev"}
    SHEETS.mkdir(parents=True, exist_ok=True)
    plan = {k: spread([(v, s) for v, rows in recordings.items() for s in runs(rows, KINDS[k])], args.per_sheet)
            for k in args.kinds}
    wanted = {v: sorted({s["stamp"] for picks in plan.values() for w, s in picks if w == v}) for v in folds}
    with ThreadPoolExecutor(6) as pool:
        got = dict(zip(wanted, pool.map(lambda v: images(v, folds[v], wanted[v]) if wanted[v] else {}, wanted)))
    for kind, picks in plan.items():
        tiles = []
        for v, s in picks:
            path = got[v].get(s["stamp"])
            if path is None:
                continue
            lens = replay.Images(fetch.DATA / v / "lowres_wide_intrinsics.zip").at(s["stamp"])
            truth = s["truth"] or {}
            floor = "none" if s["floor_error_m"] is None else f"{s['floor_error_m']:+.2f}"
            distance = s["low_xzr"][2] if s["low_xzr"] else s["range_m"]
            title = (f"{v} #{s['frame']} {s['state'][:8]}\nfloor {floor} m  range "
                     f"{'-' if distance is None else f'{distance:.2f}'}\n{truth.get('verdict', 'no laser')} "
                     f"{truth.get('patch', '')} {'warn' if s['low_warning'] else ''}")
            tiles.append(tile(path, s, list(map(float, lens.split()))[2:], title))
        if tiles:
            sheet(kind, tiles)
        print(kind, len(tiles), "images")


if __name__ == "__main__":
    main()
