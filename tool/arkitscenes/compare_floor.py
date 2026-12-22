"""Compare two replay_lane.py runs on the same homes, reading by reading, and apply the pass rules.

The pass rules were written after the development runs and before the holdout was opened.
"""
import argparse
from collections import Counter
import json
from pathlib import Path

from replay_lane import FINAL, OUT, RIGHT_FLOOR_M, WRONG_FLOOR_M

RULES = {
    "more_right_floors": "The right floor is found in at least 15 points more of all readings",
    "most_homes_gain": "At least 6 of 8 homes gain right floors, and none loses more than 2 points",
    "wrong_floors": "Wrong floors are no larger a share of all readings than before",
    "reports_hold": "At most 2% of laser-checked obstacle reports have nothing in or near the lane",
    "nothing_real_lost": "No obstacle or low-obstacle reading that had the right floor before is lost",
}


def right(s):
    return s["floor_error_m"] is not None and abs(s["floor_error_m"]) <= RIGHT_FLOOR_M


def wrong(s):
    return s["floor_error_m"] is not None and abs(s["floor_error_m"]) > WRONG_FLOOR_M


def reported(s):
    return s["state"] == "OBSTACLE" or bool(s["low_xzr"])


def describe(rows):
    n = len(rows)
    laser = Counter(s["truth"]["verdict"] for s in rows if s["truth"])
    found = sum(s["floor_error_m"] is not None for s in rows)
    return dict(readings=n, no_floor=n - found, right=sum(map(right, rows)), wrong=sum(map(wrong, rows)),
                remembered=sum(s.get("floor_seen") is False and s["floor_m"] is not None for s in rows),
                quiet_on_wrong_floor=sum(s["state"] == "NO_OBSERVATION" and not s["low_xzr"] and wrong(s) for s in rows),
                laser=dict(laser), low_confirmed=sum(s["gate"] == "lowPair" for s in rows),
                low_warnings=sum(s["low_warning"] for s in rows), early_warnings=sum(s["early"] for s in rows))


def share(part, whole):
    return 100 * part / whole if whole else 0.


def compare(before, after):
    if list(before) != list(after) or any(
            [s["t_us"] for s in before[v]] != [s["t_us"] for s in after[v]] for v in before):
        raise ValueError("The two runs do not cover the same readings")
    pairs = [(v, a, b) for v in before for a, b in zip(before[v], after[v])]
    groups = {"all": pairs, "phone_like": [p for p in pairs if p[1]["upright"]]}
    result = {k: dict(before=describe([a for _, a, _ in g]), after=describe([b for *_, b in g]))
              for k, g in groups.items()}
    result["homes"] = {v: {k: [share(sum(map(test, run[v])), len(run[v])) for run in (before, after)]
                           for k, test in (("right", right), ("wrong", wrong))} for v in before}
    result["lost"] = [dict(video_id=v, frame=a["frame"], floor_error_before_m=a["floor_error_m"],
                           was=a["state"], now=b["state"], reason=b["reason"])
                      for v, a, b in pairs if reported(a) and not reported(b)]
    result["lost_with_right_floor"] = sum(abs(r["floor_error_before_m"]) <= WRONG_FLOOR_M for r in result["lost"]
                                          if r["floor_error_before_m"] is not None)
    old, new = result["all"]["before"], result["all"]["after"]
    gains = [h["right"][1] - h["right"][0] for h in result["homes"].values()]
    reports = new["laser"].get("agrees", 0) + new["laser"].get("false", 0)
    n = len(pairs)
    result["passed"] = dict(
        more_right_floors=share(new["right"] - old["right"], n) >= 15,
        most_homes_gain=sum(g > 0 for g in gains) >= .75 * len(gains) and min(gains) >= -2,
        wrong_floors=new["wrong"] <= old["wrong"],
        reports_hold=reports > 0 and share(new["laser"].get("false", 0), reports) <= 2,
        nothing_real_lost=result["lost_with_right_floor"] == 0)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--final-check", action="store_true", help="the holdout runs, not the development ones")
    args = parser.parse_args()
    folders = [FINAL / "current", FINAL / "finder"] if args.final_check else [OUT, OUT.with_name("dev-finder")]
    result = compare(*(json.loads((f / "moments.json").read_text(encoding="utf-8")) for f in folders))
    (folders[1] / "comparison.json").write_text(json.dumps(result, indent=1, allow_nan=False) + "\n", encoding="utf-8")
    print(json.dumps({k: v for k, v in result.items() if k != "lost"}, indent=1))


if __name__ == "__main__":
    main()
