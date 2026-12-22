"""Choose ARKitScenes recordings by a fixed hash order, before any of them is opened.

Portrait recordings with laser-scanned depth, one per home. The first DEV homes may be
inspected and used for development. The next HOLDOUT homes are only downloaded and
checksummed until a frozen rule is tested on them once.
"""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
LISTS = REPO / "output/arkitscenes/lists"
MANIFEST = Path(__file__).with_name("recordings.json")
SEED = "bagdar-arkitscenes-2026-12-22"
DEV, HOLDOUT = 12, 8
# download_data.py: no camera path (lowres_wide.traj) exists for these recordings.
NO_PATH = set("""47334522 47334523 42897421 45261582 47333152 47333155 48458535 48018733 47429677 48458541
42897848 47895482 47333960 47430089 42899148 42897612 42899153 42446164 48018149 47332198 47334515
45663223 45663226 45663227""".split())


def rank(video_id):
    return sha256(f"{SEED}:{video_id}".encode()).hexdigest()


def choose(rows, dev=DEV, holdout=HOLDOUT):
    """Portrait means the sky is on the left edge of the landscape sensor image."""
    pool = [r for r in rows if r["is_in_upsampling"] == "True" and r["sky_direction"] == "Left"
            and r["visit_id"] not in ("", "NA") and r["video_id"] not in NO_PATH]
    chosen, homes = [], set()
    for r in sorted(pool, key=lambda r: rank(r["video_id"])):
        home = int(float(r["visit_id"]))
        if home in homes:
            continue
        homes.add(home)
        chosen.append(dict(video_id=r["video_id"], visit_id=home, fold=r["fold"],
                           split="dev" if len(chosen) < dev else "holdout"))
        if len(chosen) == dev + holdout:
            return chosen
    raise ValueError("Not enough recordings")


def main():
    argparse.ArgumentParser(description=__doc__).parse_args()
    source = LISTS / "metadata.csv"
    with source.open(newline="", encoding="utf-8") as f:
        chosen = choose(list(csv.DictReader(f)))
    if MANIFEST.exists() and json.loads(MANIFEST.read_text(encoding="utf-8"))["recordings"] != chosen:
        raise SystemExit("recordings.json already fixes a different selection")
    MANIFEST.write_text(json.dumps(dict(
        description="ARKitScenes recordings fixed before opening any of them. Never move a recording from "
                    "holdout to dev without recording it in the report.",
        seed=SEED, metadata_sha256=sha256(source.read_bytes()).hexdigest(), recordings=chosen), indent=1) + "\n",
        encoding="utf-8")
    for r in chosen:
        print(r["split"], r["video_id"], r["visit_id"], r["fold"])


if __name__ == "__main__":
    main()
