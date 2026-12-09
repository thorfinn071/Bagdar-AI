"""Choose and check the low-obstacle slice rule on the dev walks.

Reads the per-band features that lowobs_bands_test.dart writes (the app's own floor
fit on every recorded MiDaS frame) and tries slice rules next to the shipped lane
check, without a 3-minute replay per rule:

    flutter test --no-pub tool/app_replay/lowobs_bands_test.dart
    python -B tool/app_replay/lowobs_bands.py

A slice rule looks at windows of `win` metres between `near` and `far` and counts
a frame when one window has more than `th` of its lane pixels raised by more than
`residual` above the floor. It confirms on `k` of the last `n` frames, and either
the lane check or the slice rule confirming is a warning.

The rule is chosen leaving one corridor out at a time. On the other corridors it
must keep every caught object and the railing, add no warning before an object
is within 2.5 m, and keep every empty and beside walk under `margin` x `th`. The
held-out corridor is then scored with that rule. The held-out numbers are the
honest estimate; the rule chosen on all walks is what the app ships
(LowObstacleDetector.kBand*), and the script fails if they differ.

Writes output/app-replay/lowobs-bands/report.json and report.md. Software replay
of iPhone dev recordings, not a phone result.
"""

import argparse
import itertools
import json
from pathlib import Path
import sys

import numpy as np

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
FEATURES = REPO / "output/app-replay/lowobs-bands/features.jsonl"
WALKS = HERE / "walks.json"
OUT = REPO / "output/app-replay/lowobs-bands"

CAUGHT_WITHIN_M = 2.5  # as evaluate.py
LANE_MIN_FRACTION = 0.20  # LowObstacleDetector.kMinLaneHitFraction
LANE_MIN_PIXELS = 200  # LowObstacleDetector.kMinLanePixels
SLICE_MIN_PIXELS = 100  # LowObstacleDetector.kBandMinPixels
CONFIRM = (3, 4)  # LowObstacleDetector.kConfirmHits, kConfirmWindow

# What LowObstacleDetector ships: model, residual, near, far, window, k, n, threshold.
SHIPPED = ("app_row", 0.10, 1.2, 1.8, 0.2, 3, 4, 0.35)

GRID = {
    "residual": [0.10, 0.12, 0.15, 0.20, 0.30],
    "near": [1.0, 1.2, 1.4],
    "far": [1.8, 2.0, 2.2, 2.5],
    "win": [0.2, 0.3, 0.5],
    "confirm": [(3, 4), (3, 3), (4, 5)],
    "th": [0.2, 0.25, 0.3, 0.35, 0.4, 0.45, 0.5, 0.6, 0.7],
}


def confirm(hits, k, n):
    """True where at least k of the last n frames (this one included) are hits."""
    hits = np.asarray(hits, bool)
    c = np.concatenate([[0], np.cumsum(hits)])
    i = np.arange(len(hits))
    return (c[i + 1] - c[np.maximum(0, i - n + 1)]) >= k


def kth_of_last(values, k, n):
    """k-th largest of the last n values; `> th` here equals confirm(values > th, k, n)."""
    values = np.asarray(values, float)
    T = len(values)
    pad = np.concatenate([np.full(n - 1, -np.inf), values])
    window = np.stack([pad[i:i + T] for i in range(n)], 1)
    return np.sort(window, 1)[:, ::-1][:, k - 1]


def window_fractions(px, hits, win_bands, min_px):
    """Raised share of every window of `win_bands` bands; 0 where it has too few pixels."""
    cp = np.concatenate([np.zeros((len(px), 1)), np.cumsum(px, 1)], 1)
    ch = np.concatenate([np.zeros((len(px), 1)), np.cumsum(hits, 1)], 1)
    p = cp[:, win_bands:] - cp[:, :-win_bands]
    h = ch[:, win_bands:] - ch[:, :-win_bands]
    return np.where(p >= min_px, h / np.maximum(p, 1), 0.0)


def load(features_path, walks_path):
    walks_meta = {w["id"]: w for w in json.loads(Path(walks_path).read_text(encoding="utf-8"))["walks"]}
    bad = [w for w, m in walks_meta.items() if m.get("split") != "dev"]
    if bad:
        raise SystemExit(f"only dev walks may be used, found: {bad}")
    header, walks, frames = None, {}, {}
    with Path(features_path).open(encoding="utf-8") as stream:
        for line in stream:
            e = json.loads(line)
            if e["type"] == "header":
                header = e
            elif e["type"] == "walk":
                walks[e["walk"]] = e
                frames[e["walk"]] = []
            else:
                frames[e["walk"]].append(e)
    if header is None:
        raise SystemExit(f"{features_path} has no header")
    missing = sorted(set(walks_meta) - set(walks))
    if missing:
        raise SystemExit(f"{features_path} lacks walks: {missing}")
    models = [m["name"] for m in header["models"]]
    data = {}
    for w, fs in frames.items():
        meta = walks_meta[w]
        if len(fs) != walks[w]["depth_frames"]:
            raise SystemExit(f"{w}: {len(fs)} of {walks[w]['depth_frames']} depth frames")
        fs.sort(key=lambda e: e["depth"])
        T = len(fs)
        d = {
            "role": "real_hazard" if meta.get("real_hazard") else meta["kind"],
            "group": w.split("/")[0],
            "t": np.array([e["t_us"] for e in fs]),
            "px": {}, "hits": {},
        }
        cam = walks[w]["camera_frames"]
        cam_t = np.array([c[0] for c in cam])
        idx = np.searchsorted(cam_t, d["t"], side="right") - 1
        d["target"] = np.array([np.nan if i < 0 or cam[i][1] is None else cam[i][1] for i in idx])
        for m in models:
            px = np.zeros((T, header["band_count"]))
            hits = np.zeros((len(header["residuals"]), T, header["band_count"]))
            for i, e in enumerate(fs):
                mm = e["models"][m]
                if mm is not None:
                    px[i] = mm["px"]
                    hits[:, i, :] = mm["hits"]
            d["px"][m], d["hits"][m] = px, hits
        lane = np.array([(e["models"]["app"] or {"app_lane": [0, 0]})["app_lane"] for e in fs], float)
        lane_frac = np.where(lane[:, 0] >= LANE_MIN_PIXELS, lane[:, 1] / np.maximum(lane[:, 0], 1), 0.0)
        d["lane_confirmed"] = confirm(lane_frac > LANE_MIN_FRACTION, *CONFIRM)
        data[w] = d
    return header, data


def slice_values(header, d, model, residual, near, far, win):
    """Per frame, the most raised window between near and far."""
    b0, step = header["band_start_m"], header["band_step_m"]
    nw = int(round(win / step))
    a, b = int(round((near - b0) / step)), int(round((far - b0) / step))
    if b - a < nw:
        return None
    ri = header["residuals"].index(residual)
    frac = window_fractions(d["px"][model], d["hits"][model][ri], nw, SLICE_MIN_PIXELS)
    return frac[:, a:b - nw + 1].max(1)


def walk_result(d, confirmed):
    """First warning distance within 2.5 m, early warnings, and whether it warned at all."""
    near = confirmed & (d["target"] <= CAUGHT_WITHIN_M)
    first = d["target"][np.nonzero(near)[0][0]] if near.any() else None
    early = int((confirmed & ~(d["target"] <= CAUGHT_WITHIN_M)).sum()) if d["role"] == "ahead" else 0
    return {"first_m": None if first is None else float(first), "early": early, "warned": bool(confirmed.any())}


def families(header, data):
    """Every grid family with its k-th-of-last-n slice values per walk."""
    out = []
    # The order decides exact ties in choose(): model, residual, window, near, far, confirm.
    for model in [m["name"] for m in header["models"]]:
        for residual, win, near, far, (k, n) in itertools.product(
                GRID["residual"], GRID["win"], GRID["near"], GRID["far"], GRID["confirm"]):
            values = {}
            for w, d in data.items():
                v = slice_values(header, d, model, residual, near, far, win)
                if v is None:
                    break
                values[w] = kth_of_last(v, k, n)
            else:
                out.append(((model, residual, near, far, win, k, n), values))
    return out


def score(data, values, th, walks):
    """Per-walk results of lane check OR slice rule at threshold th."""
    res = {}
    for w in walks:
        d = data[w]
        res[w] = walk_result(d, d["lane_confirmed"] | (values[w] > th))
    return res


def choose(data, fams, train, margin):
    base = {w: walk_result(data[w], data[w]["lane_confirmed"]) for w in train}
    ahead = [w for w in train if data[w]["role"] == "ahead"]
    other = [w for w in train if data[w]["role"] in ("empty", "beside")]
    rails = [w for w in train if data[w]["role"] == "real_hazard"]
    base_caught = sum(base[w]["first_m"] is not None for w in ahead)
    base_early = sum(base[w]["early"] for w in ahead)
    best = None
    for family, values in fams:
        worst = max((values[w].max() for w in other), default=0.0)
        for th in GRID["th"]:
            if worst >= margin * th:
                continue
            res = score(data, values, th, ahead + rails)
            if sum(res[w]["early"] for w in ahead) > base_early:
                continue
            if sum(res[w]["first_m"] is not None for w in ahead) < base_caught:
                continue
            if not all(res[w]["warned"] for w in rails if base[w]["warned"]):
                continue
            mean = float(np.mean([res[w]["first_m"] or 0.0 for w in ahead]))
            key = (round(mean, 3), th, family[1])  # ties: stricter threshold, then residual
            if best is None or key > best[0]:
                best = (key, family + (th,))
    return best[1] if best else None


def summarize(data, results, walks):
    ahead = [w for w in walks if data[w]["role"] == "ahead"]
    firsts = [results[w]["first_m"] for w in ahead]
    caught = [x for x in firsts if x is not None]
    return {
        "ahead_walks": len(ahead),
        "ahead_caught": len(caught),
        "median_first_m": round(float(np.median(caught)), 2) if caught else None,
        "warned_at_1m_or_more": sum(x >= 1.0 for x in caught),
        "warned_at_1.5m_or_more": sum(x >= 1.5 for x in caught),
        "early_warnings": sum(results[w]["early"] for w in ahead),
        "empty_walks_warned": sum(results[w]["warned"] for w in walks if data[w]["role"] == "empty"),
        "beside_walks_warned": sum(results[w]["warned"] for w in walks if data[w]["role"] == "beside"),
        "railing_warned": all(results[w]["warned"] for w in walks if data[w]["role"] == "real_hazard"),
    }


def rule_results(data, fams, rule, walks):
    family, th = tuple(rule[:-1]), rule[-1]
    values = dict(fams)[family]
    return score(data, values, th, walks)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--features", default=FEATURES)
    parser.add_argument("--walks", default=WALKS)
    parser.add_argument("--out", default=OUT)
    parser.add_argument("--margin", type=float, default=0.7,
                        help="empty and beside walks must stay under margin x threshold (default 0.7)")
    args = parser.parse_args(argv)

    header, data = load(args.features, args.walks)
    walks = sorted(data)
    fams = families(header, data)
    lane_only = {w: walk_result(data[w], data[w]["lane_confirmed"]) for w in walks}

    held_rules, held = {}, {}
    for group in sorted({data[w]["group"] for w in walks}):
        train = [w for w in walks if data[w]["group"] != group]
        test = [w for w in walks if data[w]["group"] == group]
        rule = choose(data, fams, train, args.margin)
        held_rules[group] = rule
        held.update(rule_results(data, fams, rule, test) if rule else {w: lane_only[w] for w in test})

    chosen = choose(data, fams, walks, args.margin)
    all_walks = rule_results(data, fams, chosen, walks)
    report = {
        "about": "Low-obstacle slice rule on the dev walks; software replay of iPhone recordings, not a phone result.",
        "margin": args.margin,
        "lane_check_only": summarize(data, lane_only, walks),
        "held_out": summarize(data, held, walks),
        "held_out_rules": {g: list(r) if r else None for g, r in held_rules.items()},
        "chosen_on_all_walks": list(chosen) if chosen else None,
        "chosen_on_all_walks_result": summarize(data, all_walks, walks),
        "shipped": list(SHIPPED),
        "per_walk": {w: {"role": data[w]["role"], "lane_only_m": lane_only[w]["first_m"],
                         "held_out_m": held[w]["first_m"], "chosen_m": all_walks[w]["first_m"],
                         "held_out_warned": held[w]["warned"]} for w in walks},
    }
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.json").write_text(json.dumps(report, indent=1), encoding="utf-8")
    lines = ["# Low-obstacle slice rule, dev walks", "", report["about"], "",
             f"Empty and beside walks must stay under {args.margin} x threshold.", "",
             "| | Lane check only | Held out (corridor left out) | Chosen on all walks |", "| --- | --- | --- | --- |"]
    for key in report["held_out"]:
        lines.append(f"| {key} | {report['lane_check_only'][key]} | {report['held_out'][key]} |"
                     f" {report['chosen_on_all_walks_result'][key]} |")
    lines += ["", f"Chosen on all walks: `{report['chosen_on_all_walks']}`. Shipped: `{list(SHIPPED)}`.", ""]
    (out / "report.md").write_text("\n".join(lines), encoding="utf-8")
    print("\n".join(lines))
    if chosen is None or tuple(chosen) != SHIPPED:
        print(f"FAIL: the rule chosen on all walks {chosen} is not what the app ships {SHIPPED}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
