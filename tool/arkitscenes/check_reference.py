"""Check the laser floor reference of every home against a second one from all of its iPad depth.

Written after the final check, because one holdout home had a reference above its camera. It changes
no recorded result. It lists the homes whose laser reference cannot be a floor and scores the final
check again with the second reference in those homes only.
"""
from concurrent.futures import ProcessPoolExecutor
import json

import numpy as np

import replay_lane as homes
from compare_floor import share

MIN_BELOW_CAMERA_M = .3


def ipad_floor(video_id, rows):
    folder = homes.DATA / video_id
    depth, confidence = homes.Images(folder / homes.DEPTH), homes.Images(folder / "confidence.zip")
    camera, heights = homes.Images(folder / "lowres_wide_intrinsics.zip"), []
    for s in rows[::5]:
        mm = homes.picture(depth.at(s["stamp"]), homes.NATIVE, {"I;16", "I;16B", "I"})[::2, ::2]
        level = homes.picture(confidence.at(s["stamp"]), homes.NATIVE, {"L"})[::2, ::2]
        view = dict(pose=s["pose"], intrinsics=list(map(float, camera.at(s["stamp"]).split()))[2:])
        p = homes.points(view, np.where(level == 2, mm, 0).astype(">u2").tobytes(), view)
        heights.append(p["y"][p["valid"] & (p["y"] < p["origin_y"] - MIN_BELOW_CAMERA_M)])
    return homes.room_floor(heights)


def check(job):
    video_id, rows = job
    camera = np.array([s["pose"][13] for s in rows])
    laser = float(rows[0]["pose"][13] - rows[0]["camera_height_m"])
    return dict(video_id=video_id, laser_minus_ipad_m=laser - ipad_floor(video_id, rows), laser_y=laser,
                camera_above_laser_floor_m=float(np.median(camera - laser)))


def score(rows, shift):
    errors = [s["floor_error_m"] + shift for s in rows if s["floor_error_m"] is not None]
    return (sum(abs(e) <= homes.RIGHT_FLOOR_M for e in errors), sum(abs(e) > homes.WRONG_FLOOR_M for e in errors))


def main():
    runs = {name: {k: json.loads((folder / k / "moments.json").read_text(encoding="utf-8")) for k in keys}
            for name, folder, keys in (("dev", homes.OUT.parent, ("dev", "dev-finder")),
                                       ("final", homes.FINAL, ("current", "finder")))}
    jobs = [job for pair in runs.values() for job in next(iter(pair.values())).items()]
    with ProcessPoolExecutor(6) as pool:
        found = {r["video_id"]: r for r in pool.map(check, jobs)}
    bad = [v for v, r in found.items() if r["camera_above_laser_floor_m"] < MIN_BELOW_CAMERA_M]
    report = dict(homes=found, not_a_floor=bad)
    before, after = runs["final"].values()
    for name, kept, shift in (("without_those_homes", [v for v in before if v not in bad], {}),
                              ("with_the_second_reference", list(before),
                               {v: found[v]["laser_minus_ipad_m"] for v in bad})):
        n = sum(len(before[v]) for v in kept)
        report[name] = dict(readings=n)
        for label, run in (("before", before), ("after", after)):
            good, wrong = map(sum, zip(*(score(run[v], shift.get(v, 0.)) for v in kept)))
            report[name][label] = dict(right=good, right_percent=share(good, n), wrong=wrong, wrong_percent=share(wrong, n))
    (homes.FINAL / "reference_check.json").write_text(json.dumps(report, indent=1, allow_nan=False) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
