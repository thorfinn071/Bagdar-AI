"""Explain the 17 later Research requests in the frozen December 14 replay.

Targets are used only for post-hoc scoring. This reads the development set
and writes local review material, including images if explicitly requested.
"""

import argparse
from collections import Counter, defaultdict, deque
import csv
import json
from math import dist
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw

import stage3_features as geometry
from audit_side_check import DRIVER, ROOT, replay, score, support_map, write_csv
from evaluate_lidar import LOG, SAMPLES, load_run, read
from export_lidar import INPUTS, digest, read_png
from review_lidar import mark
from walk_geometry import DEFAULT_CAPTURES, load_odometry, walk_stem

TRACE = ROOT / "sampled-frames.csv"
OUT = ROOT.parent / "delays"
FROZEN = {
    TRACE: "5be17c0adddad9055398bebc6e34f220ed8593f3208910ca49e4cdd9f6637e92",
    LOG: "3c6511f8cad86b4c0f327ddbd23ca34b1007317b30de45cbad4fc44ec6cdc87f",
    SAMPLES: "38caf719299d1a94d1c24f147113fecef47b3862d565b972c602bda9fafd406f",
    geometry.FEATURES: "e0fc858d66c3b3904d0a60bd66439ff83de49d73e5c8135bcd3b26f440d6818f",
}


def first_request(rows, stream):
    return next(i for i, row in enumerate(rows)
                if row[stream] == "WARNING" and float(row["target_m"]) <= 2.5)


def low_probes(row, sample, feature, fast, slow):
    """Additional low evidence. Never infer travel on a skipped tick."""
    if (row["observation"] != "ahead" or sample["low_xzr"] is None or
            fast["reason"] != "lowPair" or row["support"] != "-"):
        return []
    probes = ["pair_only"]
    if slow and slow["reason"] == "awaitingConfirmation" and sample["low_in_travel"]:
        probes.append("faster_pair")
    if (slow and slow["reason"] == "lowPair" and not sample["heading_known"]
            and feature["heading"] == "stationary"):
        probes.append("stationary_pair")
    return probes


def target_support(sample, offset, optical, points, radius):
    """Is a return near the saved position compatible with the reported range?"""
    if sample["low_xzr"] is not None:
        patch = np.array(sample["low_xzr"][:2]) - sample["pose"][12:15:2]
        return bool(np.linalg.norm(patch - offset) <= radius)
    if sample["state"] != "OBSTACLE":
        return False
    xz, height, valid = points
    forward = xz @ optical
    side = xz @ [-optical[1], optical[0]]
    mask = (valid & (height >= .15) & (height <= 1.30) & (np.abs(side) <= .40)
            & (forward >= .75) & (forward <= 2)
            & (np.abs(forward - sample["range_m"]) <= .20)
            & (np.square(xz - offset).sum(axis=2) <= radius ** 2))
    return geometry.cells(mask) >= 8


def chair_trace(boxes, points, origin, direction, sample, feature):
    """Expose intermediate values rejected by the frozen feature extractor."""
    boxes = [b for b in boxes if b[0] == "chair" and b[1] >= .5]
    localized = [p for b in boxes if (p := geometry.object_support(b, *points, origin, direction))]
    in_lane = [p for p in localized if p["range"] is not None and
               .75 <= p["range"] <= 2 and abs(p["lateral"]) <= .40]
    p = in_lane[0] if len(in_lane) == 1 else localized[0] if len(localized) == 1 else None
    if feature["floor_cells"] < 8:
        gate = "floor"
    elif not boxes:
        gate = "no_box"
    elif not localized:
        gate = "localization"
    elif direction is None:
        gate = "heading_" + feature["heading"]
    elif not in_lane:
        gate = "outside_lane" if any(.75 <= q["range"] <= 2 for q in localized) else "range"
    elif len(in_lane) > 1:
        gate = "ambiguous"
    elif sample["state"] != "OBSTACLE":
        gate = "no_ordinary"
    elif abs(p["range"] - sample["range_m"]) > .4:
        gate = "range_mismatch"
    elif feature["chair"] is None:
        raise ValueError("Missing saved chair")
    else:
        gate = "optical_side" if abs(feature["chair"]["optical_side"]) > .4 else "eligible"
    if (gate in ("eligible", "optical_side")) != (feature["chair"] is not None):
        raise ValueError("Chair reconstruction disagrees with saved feature")
    return {"chair_gate": gate, "chair_score": max((b[1] for b in boxes), default=None),
            "localized": len(localized), "chair_forward_m": p and p["range"],
            "chair_lateral_m": p and p["lateral"]}


def inspect(walk, packet, rows, features, decisions, start, end, captures, rgb_hash, sheet):
    name = walk["id"]
    path = captures / walk["archive"]
    meta = INPUTS / (walk_stem(name) + ".json")
    y8 = INPUTS / (walk_stem(name) + ".y8")
    if (digest(path) != walk["sha256"] or walk["sha256"] != packet["sha256"]
            or digest(meta) != packet["meta_sha256"] or digest(y8) != rgb_hash):
        raise ValueError(f"Changed recording or camera inputs for {name}")
    rgb = read(meta)["frames"]
    history, ticks = deque(), []
    with ZipFile(path) as archive:
        prefix, _ = load_odometry(archive)
        for i, (s, feat, camera) in enumerate(zip(packet["frames"], features, rgb, strict=True)):
            if i > end:
                break
            n, t = s["frame"], s["t_us"]
            if (n, t) != (camera["frame"], camera["t_us"]):
                raise ValueError("Camera frame mismatch")
            pose = np.array(s["pose"]).reshape(4, 4, order="F")
            origin, optical = pose[[0, 2], 3], -pose[[0, 2], 2]
            if feat["heading"] == "unavailable":
                history.clear()
                direction = None
            else:
                optical /= np.linalg.norm(optical)
                direction, state = geometry.heading(history, t, origin, optical)
                if state != feat["heading"]:
                    raise ValueError("Wrong heading history")
            if i < start:
                continue
            row = rows[i]
            fast, slow = decisions[i]
            offset = np.array(walk["target"]["xz"]) - origin
            points = None
            if feat["heading"] != "unavailable":
                depth = read_png(archive, f"{prefix}depth/{n:06d}.png", {"I;16", "I;16B"})[::2, ::2]
                conf = read_png(archive, f"{prefix}confidence/{n:06d}.png", {"L"})[::2, ::2]
                points = geometry.project(s, packet["native_size"], depth, conf)
            tick = {k: row[k] for k in ("walk", "frame", "t_us", "state", "observation", "range_m",
                                        "support", "raised_patch", "recent_stop", "request", "early_patch")}
            tick.update(target_m=float(row["target_m"]), target_side_m=float(offset @ [-optical[1], optical[0]]),
                        low_error_m=dist(s["low_xzr"][:2], walk["target"]["xz"]) if s["low_xzr"] else None,
                        fast=fast["reason"], slow=slow and slow["reason"],
                        low_heading=slow and s["heading_known"], low_in_travel=slow and s["low_in_travel"],
                        stage3_heading=feat["heading"], profile_reason=row["reason"])
            for cm in (20, 30, 40):
                tick[f"near_{cm}"] = (row["observation"] == "ahead" and points is not None
                                      and target_support(s, offset, optical, points, cm / 100))
            if points is not None:
                tick.update(chair_trace(camera["detections"], points, origin, direction, s, feat))
            ticks.append(tick)
    if sheet is not None:
        add_images(sheet, y8, packet, walk, ticks)
    return ticks


def add_images(sheet, y8, packet, walk, ticks):
    near = next((e for e in ticks if e["near_30"]), None)
    with y8.open("rb") as file:
        for col, e in enumerate((ticks[0], near, ticks[len(ticks) // 2], ticks[-2], ticks[-1])):
            if e is None:
                continue
            frame = int(e["frame"])
            s = packet["frames"][frame // 6]
            if s["frame"] != frame:
                raise ValueError("Wrong image")
            file.seek(frame // 6 * 640 * 480)
            raw = Image.frombytes("L", (640, 480), file.read(640 * 480))
            image = raw.transpose(Image.Transpose.ROTATE_270).resize((180, 240)).convert("RGB")
            if s["floor_m"]:
                draw = ImageDraw.Draw(image)
                mark(draw, s, packet["native_size"], walk["target"]["xz"], "cyan")
                if s["low_xzr"]:
                    mark(draw, s, packet["native_size"], s["low_xzr"][:2], "red")
            sheet.paste(image, (col * 184, 16))
            ImageDraw.Draw(sheet).text((col * 184, 256), f"{frame}   {e['target_m']:.2f} m")
    ImageDraw.Draw(sheet).text((0, 0), walk["id"])


def describe(ticks, rows):
    first, last = ticks[0], ticks[-1]
    summary = {"walk": first["walk"], "original": first["frame"], "trial": last["frame"],
               "delay_us": int(last["t_us"]) - int(first["t_us"]),
               "original_m": first["target_m"], "trial_m": last["target_m"],
               "original_side_m": first["target_side_m"], "trial_support": last["support"],
               "trial_profile": last["raised_patch"]}
    for cm in (20, 30, 40):
        near = next((e for e in ticks if e[f"near_{cm}"]), None)
        summary[f"first_{cm}"] = near and near["frame"]
        summary[f"remaining_{cm}_us"] = near and int(last["t_us"]) - int(near["t_us"])
    below = next((r for r in rows if float(r["target_m"]) < 1.5), None)
    summary["first_below_1_5"] = below and below["frame"]
    summary["to_below_1_5_us"] = below and int(below["t_us"]) - int(last["t_us"])
    return summary


def compare_probes(args, additions):
    """Rerun every tick, including follow-ups, with one change per stream."""
    support = support_map()
    rows = replay(args, False, support)
    with TemporaryDirectory() as folder:
        check = Path(folder) / "control.csv"
        write_csv(check, rows)
        if digest(check) != FROZEN[TRACE]:
            raise ValueError("Fresh replay disagrees with frozen Research trace")
    # The combined probe can start an episode, never keep it active.
    additions["first_low"] = additions["faster_pair"] | additions["stationary_pair"]
    for name, extra in additions.items():
        if support.keys() & extra:
            raise ValueError("Would replace an existing cue")
        code = "first_low" if name == "first_low" else "low"
        trial = replay(args, False, support | dict.fromkeys(extra, code))
        for row, test in zip(rows, trial, strict=True):
            if any(row[k] != test[k] for k in ("walk", "frame", "t_us", "state", "observation", "request")):
                raise ValueError("Unpaired Research control")
            row[name] = test["early_patch"]
    streams = ["request", "early_patch", *additions]
    totals, walks = score(rows, streams)
    write_csv(OUT / "probe-walks.csv", walks)
    write_csv(OUT / "probe-frames.csv", rows, ["walk", "frame", "t_us", "target_m", *streams])
    return {"streams": totals, "added_ticks": {k: len(v) for k, v in additions.items()},
            "driver": digest(DRIVER)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--images", action="store_true", help="Write private grayscale review sheets")
    parser.add_argument("--replay", action="store_true", help="Replay the four low-obstacle probes")
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    args = parser.parse_args()
    if any(digest(path) != expected for path, expected in FROZEN.items()):
        raise ValueError("Expected frozen December 14 samples, features and warning trace")
    _, walks, manifest, events, samples, _ = load_run()
    features = read(geometry.FEATURES)
    if features["samples"] != digest(SAMPLES) or features["export"] != digest(Path(geometry.__file__)):
        raise ValueError("Geometry version mismatch")
    traces = defaultdict(list)
    with TRACE.open(encoding="utf-8") as file:
        for row in csv.DictReader(file):
            traces[row["walk"]].append(row)
    cues = support_map()
    cases, timeline, probes, sheets = [], [], [], []
    additions = {label: set() for label in ("faster_pair", "stationary_pair", "pair_only")}
    counts = Counter()
    for walk, packet in zip(manifest, samples["walks"], strict=True):
        name = walk["id"]
        if name != packet["walk"] or walk["split"] != "dev":
            raise ValueError("Unexpected recording")
        rows, feats = traces.pop(name), features["walks"][name]
        kind = rows[0]["kind"]
        counts[kind] += 1
        slow = {e["frame"]: e for e in events[name] if e["type"] == "decision"}
        fast = [e for e in events[name] if e["type"] == "rate_decision"]
        decisions = []
        first = next((int(r["t_us"]) for r in rows if r["early_patch"] == "WARNING"), None)
        for row, s, feature, rate in zip(rows, packet["frames"], feats, fast, strict=True):
            n, t = int(row["frame"]), int(row["t_us"])
            normal = slow.get(n)
            if (any((e["frame"], e["t_us"]) != (n, t) for e in (s, feature, rate))
                    or (normal and normal["t_us"] != t) or row["state"] != s["state"]
                    or cues.pop((name, n, t), "-") != row["support"]):
                raise ValueError(f"Unpaired evidence at {name} frame {n}")
            decisions.append((rate, normal))
            for label in low_probes(row, s, feature, rate, normal):
                additions[label].add((name, n, t))
                if first is None or t < first:
                    probes.append({"probe": label, "walk": name, "kind": kind, "frame": n, "t_us": t,
                                   "earlier_us": first - t if first is not None else None})
        if kind != "ahead":
            continue
        a, b = (first_request(rows, key) for key in ("request", "early_patch"))
        if a >= b:
            continue
        if first != int(rows[b]["t_us"]) or any(
                r["support"] != "-" or r["raised_patch"] == "true" or r["recent_stop"] == "true"
                for r in rows[a:b]):
            raise ValueError("Earlier evidence or warning needs separate attribution")
        sheet = Image.new("RGB", (920, 275)) if args.images else None
        ticks = inspect(walk, packet, rows, feats, decisions, a, b, args.captures,
                        walks[name].inputs["y8"], sheet)
        cases.append(describe(ticks, rows))
        timeline.extend(ticks)
        if sheet is not None:
            sheets.append(sheet)
    if traces or cues or counts != {"ahead": 20, "empty": 12, "beside": 8, "real_hazard": 1} or len(cases) != 17:
        raise ValueError("Incomplete audit")
    OUT.mkdir(parents=True, exist_ok=True)
    write_csv(OUT / "delays.csv", cases)
    write_csv(OUT / "timeline.csv", timeline, fields=list(dict.fromkeys(k for e in timeline for k in e)))
    write_csv(OUT / "opportunities.csv", probes)
    for i in range(0, len(sheets), 5):
        batch = sheets[i:i + 5]
        page = Image.new("RGB", (920, 275 * len(batch)))
        for j, sheet in enumerate(batch):
            page.paste(sheet, (0, j * 275))
        page.save(OUT / f"review-{i // 5 + 1}.png")
    summary = {"recordings": counts, "later": len(cases), "ticks": len(timeline),
               "sha256": {p.name: digest(p) for p in [*FROZEN, Path(__file__)]}}
    if args.replay:
        summary["probes"] = compare_probes(args, additions)
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"{len(cases)} later requests, {len(timeline)} ticks, {sum(counts.values())} recordings checked")


if __name__ == "__main__":
    main()
