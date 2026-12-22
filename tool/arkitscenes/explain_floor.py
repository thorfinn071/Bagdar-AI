"""Why did the lane find no floor? Repeat its floor steps on dev readings, with the real floor known."""
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import json

import numpy as np

import replay_lane as homes


def explain(job):
    video_id, rows = job
    folder = homes.DATA / video_id
    depth, confidence = homes.Images(folder / homes.DEPTH), homes.Images(folder / "confidence.zip")
    camera, found = homes.Images(folder / "lowres_wide_intrinsics.zip"), []
    for s in rows:
        if s["reason"] != "floor_unresolved":
            continue
        mm = homes.picture(depth.at(s["stamp"]), homes.NATIVE, {"I;16", "I;16B", "I"})[::2, ::2]
        level = homes.picture(confidence.at(s["stamp"]), homes.NATIVE, {"L"})[::2, ::2]
        view = dict(pose=s["pose"], intrinsics=list(map(float, camera.at(s["stamp"]).split()))[2:])
        p = homes.points(view, np.where(level == 2, mm, 0).astype(">u2").tobytes(), view)
        below = p["y"] - p["origin_y"]
        searched = (p["valid"] & (p["ahead"] >= .45) & (p["ahead"] <= 3.5) & (abs(p["side"]) < .75) &
                    (p["ray_y"] < -.23 * p["ray_ahead"]))
        floor = p["valid"] & (abs(below + s["camera_height_m"]) <= .05)
        heights = np.sort(below[searched])
        if len(heights) < 24:
            why = "under 24 points"
        else:
            band = abs(heights - heights[int((len(heights) - 1) * .3)]) <= .035
            why = "no level holds 30%" if band.sum() < .3 * len(heights) else "height outside 0.4-1.8 m"
        found.append((s["upright"], why, int((searched & floor).sum()), int(floor.sum())))
    return found


def main():
    dev = json.loads((homes.OUT / "moments.json").read_text(encoding="utf-8"))
    with ProcessPoolExecutor(6) as pool:
        rows = [r for part in pool.map(explain, dev.items()) for r in part]
    for name, group in (("all", rows), ("phone-like", [r for r in rows if r[0]])):
        print(name, len(group), dict(Counter(r[1] for r in group)),
              "200+ floor pixels searched:", sum(r[2] >= 200 for r in group),
              "| under 50 floor pixels in view:", sum(r[3] < 50 for r in group))


if __name__ == "__main__":
    main()
