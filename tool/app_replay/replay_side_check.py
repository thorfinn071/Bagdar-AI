"""Replay only the dev manifest through Android's stationary side check.

Run :app:testResearchDebugUnitTest first. Uses the Stage 2 exporter for the
hashed, matched raw inputs. Recording time substitutes for local elapsed time.
Each simulated utterance finishes on the first tick at or after 1.5 seconds.
"""
import argparse
import csv
import json
import os
from pathlib import Path
import subprocess
import tempfile

from export_lidar import write_walk, KOTLIN_CLASSES, find_stdlib
from walk_geometry import DEFAULT_CAPTURES, HERE, REPO, read_walks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--jdk", type=Path, default=os.environ.get("JAVA_HOME"))
    args = parser.parse_args()
    walks = read_walks()["walks"]
    baseline = json.loads((HERE / "baseline.json").read_text(encoding="utf-8"))
    driver = HERE / "SideCheckReplay.java"
    output = REPO / "output/side-check"
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as folder:
        cp = os.pathsep.join(map(str, (folder, KOTLIN_CLASSES, find_stdlib())))
        java = args.jdk / "bin/java" if args.jdk else "java"
        javac = args.jdk / "bin/javac" if args.jdk else "javac"
        subprocess.run([str(javac), "-cp", cp, "-d", folder, str(driver)], check=True)
        samples, paths = [], []
        for i, walk in enumerate(walks):
            path = Path(folder) / f"{i}.bin"
            meta = write_walk(walk, args.captures / walk["archive"], path, baseline)
            samples.extend((walk, frame) for frame in meta["frames"])
            paths.append(str(path))
        lines = subprocess.run([str(java), "-cp", cp, driver.stem, *paths], check=True,
                               stdout=subprocess.PIPE, text=True).stdout.splitlines()
    rows = []
    for (walk, frame), line in zip(samples, lines, strict=True):
        time, state, confirmed, patches, stable, cue = line.split(",")
        if int(time) != frame["t_us"]:
            raise ValueError("Sample order changed")
        kind = "real_hazard" if walk.get("real_hazard") else walk["kind"]
        rows.append(dict(walk=walk["id"], kind=kind, frame=frame["frame"], t_us=time,
                         state=state, observation=confirmed, patches=patches, stable=stable, request=cue))
    with (output / "frames.csv").open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)
    print("Development simulation only. No independent labels for either side.")
    for kind in ("ahead", "beside", "empty", "real_hazard"):
        group = [r for r in rows if r["kind"] == kind]
        warnings = [r for r in group if r["request"] == "WARNING"]
        sides = [r for r in group if r["request"].startswith("CHECK_")]
        print(kind, len(group), "samples,", len(warnings), "warnings in",
              len({r["walk"] for r in warnings}), "of", len({r["walk"] for r in group}), "walks,",
              len(sides), "side requests,", sum(r["request"] == "UNKNOWN" for r in group), "unknown")


if __name__ == "__main__":
    main()
