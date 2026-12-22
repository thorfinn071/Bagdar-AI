"""Compare every LiDAR warning on the 41 development walks with and without LiveFloorFinder.

FloorFinderReplay runs twice on the same readings. The run with the lane's own floor must reproduce
the recorded output/app-lidar/samples.json exactly. Both then go through the unchanged app warning
code (lidar_comparison_test.dart), and the control must repeat every recorded event. Results go to
output/app-lidar-floor. Nothing recorded is overwritten.
"""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import replay_lane as homes
from replay_lane import APP, JDK, KOTLIN_CLASSES, REPO, digest, find_stdlib

import evaluate
import evaluate_lidar
from export_lidar import DEFAULT_CAPTURES, ROOT, read_walks, write_walk
from trajectory_warning import Patch, TrajectoryWarning

OUT = REPO / "output/app-lidar-floor"
DRIVER = Path(__file__).with_name("FloorFinderReplay.java")
MEASURED = ("t_us", "state", "reason", "coverage", "floor_m", "cells", "range_m", "low_xzr", "heading_known", "low_in_travel")


def early_warnings(rows, columns):
    early, found = TrajectoryWarning(), []
    for sample, text in zip(rows, columns, strict=True):
        patch = None
        if text:
            x, z, near, side, count, optical = text.split(",")
            patch = Patch(float(x), float(z), float(near), float(side), int(count), float(optical))
        empty = sample["state"] == "NO_OBSERVATION" and not sample["low_xzr"]
        if early.update(sample["t_us"], sample["t_us"], patch, empty, "-") == "WARNING":
            found.append(sample["t_us"])
    return found


def split(lines):
    pairs = [line.split("\t") for line in lines]
    return [json.loads(a) for a, _ in pairs], [b for _, b in pairs]


def run(tmp):
    """Samples of both runs. Raises when the control differs from the recorded samples."""
    recorded = json.loads((ROOT / "samples.json").read_text(encoding="utf-8"))
    baseline = json.loads((APP / "baseline.json").read_text(encoding="utf-8"))
    manifest = read_walks()["walks"]
    files = [Path(tmp) / f"{i}.bin" for i in range(len(manifest))]
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(lambda job: write_walk(job[0], DEFAULT_CAPTURES / job[0]["archive"], job[1], baseline),
                      zip(manifest, files)))
        classpath = os.pathsep.join(map(str, (tmp, KOTLIN_CLASSES, find_stdlib())))
        subprocess.run([str(JDK / "bin/javac"), "-encoding", "UTF-8", "-cp", classpath, "-d", tmp,
                        *map(str, homes.DRIVERS), str(DRIVER)], check=True)
        current, finder = pool.map(lambda mode: split(homes.java(classpath, DRIVER.stem, [mode, *files])),
                                   ("current", "finder"))
    old = [f for walk in recorded["walks"] for f in walk["frames"]]
    for frame, sample in zip(old, current[0], strict=True):
        if any(frame[k] != sample[k] for k in MEASURED):
            raise ValueError(f"The control differs from the recorded samples at {frame['frame']}")
    start, early = 0, {}
    for walk in recorded["walks"]:
        end = start + len(walk["frames"])
        early[walk["walk"]] = [early_warnings(rows[start:end], text[start:end]) for rows, text in (current, finder)]
        for frame, sample in zip(walk["frames"], finder[0][start:end], strict=True):
            frame["before"] = {k: frame[k] for k in ("state", "reason", "floor_m", "range_m", "low_xzr")}
            frame.update(sample)
        start = end
    recorded["floor_finder"] = {name: digest(KOTLIN_CLASSES / homes.CAPTURE_PACKAGE / f"{name}.class")
                                for name in ("LiveDepthLane", "LiveFloorFinder")}
    return recorded, early


def dispatches(log):
    evaluate_lidar.LOG, evaluate_lidar.SAMPLES = log / "comparison.jsonl", log / "samples.json"
    run_info, walks, manifest, *_ = evaluate_lidar.load_run()
    summary, rows = evaluate.evaluate(run_info, walks, manifest, streams=evaluate_lidar.STREAMS)
    return summary, walks, {(r["walk"], r["stream"]): r for r in rows}


def warn(folder):
    define = f"--dart-define=BAGDAR_LIDAR_ROOT={folder.relative_to(REPO).as_posix()}"
    subprocess.run(["flutter", "test", "--no-pub", define, "tool/app_replay/lidar_comparison_test.dart"], cwd=REPO,
                   check=True, shell=os.name == "nt", stdout=subprocess.DEVNULL)


def main():
    control, trial = OUT / "current", OUT / "finder"
    for folder in (control, trial):
        folder.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory() as tmp:
        packet, early = run(tmp)
    (control / "samples.json").write_bytes((ROOT / "samples.json").read_bytes())
    (trial / "samples.json").write_text(json.dumps(packet, allow_nan=False, separators=(",", ":")), encoding="utf-8")
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(warn, (control, trial)))
    # The first line names the inputs. The Core log has been regenerated since the recorded run.
    events = [(folder / "comparison.jsonl").read_text(encoding="utf-8").splitlines()[1:] for folder in (ROOT, control)]
    if events[0] != events[1]:
        raise ValueError("The control's warnings differ from the recorded ones")
    old, old_walks, old_rows = dispatches(control)
    new, new_walks, new_rows = dispatches(trial)
    frames = [f for walk in packet["walks"] for f in walk["frames"]]
    changes = []
    for key, before in old_rows.items():
        after, (walk, stream) = new_rows[key], key
        a, b = ([[e["t_us"], e["speech_key"]] for e in w[walk].dispatches[stream]] for w in (old_walks, new_walks))
        if a != b:
            changes.append(dict(walk=walk, kind=before["kind"], stream=stream, before=a, after=b,
                                first_m=[before.get("distance_m"), after.get("distance_m")],
                                metres=[[w[walk].target_at(t) for t, _ in e] for w, e in ((old_walks, a), (new_walks, b))]))
    report = dict(
        readings=len(frames), control="equal to the recorded samples",
        floor_not_found=[sum(f["before"]["reason"] == "floor_unresolved" for f in frames),
                         sum(f["reason"] == "floor_unresolved" for f in frames)],
        remembered=sum(f["floor_m"] is not None and not f["floor_seen"] for f in frames),
        floor_moved_3cm=sum(None not in (f["floor_m"], f["before"]["floor_m"]) and
                            abs(f["floor_m"] - f["before"]["floor_m"]) > .03 for f in frames),
        states=[dict(Counter(f["before"]["state"] for f in frames)), dict(Counter(f["state"] for f in frames))],
        streams={s: [{k: r["streams"][s][k] for k in ("ahead", "empty", "beside")} for r in (old, new)]
                 for s in evaluate_lidar.STREAMS},
        early_warnings_changed={k: v for k, v in early.items() if v[0] != v[1]},
        early_warnings=[sum(len(v[i]) for v in early.values()) for i in (0, 1)],
        changes=changes, floor_finder=packet["floor_finder"],
        sources={p.name: digest(p) for p in (Path(__file__), DRIVER, APP / "lidar_comparison_test.dart")})
    (OUT / "summary.json").write_text(json.dumps(report, indent=1, allow_nan=False) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
