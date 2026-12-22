"""Recompute the Stage 2 and 3 support labels on the depth one fault schedule admitted.

Development replay only. The shared labels come from the unfaulted recording, so a
schedule that removed depth still received a LiDAR label built from it. Here every
LiDAR label is rebuilt from the admitted ticks alone: both Stage 2 gates
(fault_gates.dart), the Stage 3 heading and chair localization, the post-turn
estimate and the ChairPair check (turn_pairs.dart). Camera cues use no LiDAR and
are kept. By default a skipped tick reaches no estimator. In the optional
motion trial only the phone pose can reach the heading histories during
an injected depth fault. Neither depth gate receives a replacement reading.
"""
from collections import deque
import json
import shutil
import subprocess

import numpy as np

import stage3_features as geometry
from investigate_delays import low_probes
from turn_heading import TurnHeading, inside, within
from walk_geometry import HERE

SKIP, INVALID, TTL_US = -2, -1, 250_000
GATES = HERE / "fault_gates.dart"
PAIRS = HERE / "turn_pairs.dart"
GATE_KEYS = ("frame", "t_us", "state", "reason", "coverage", "floor_m", "cells", "range_m",
             "low_xzr", "valid_high")
CAMERA_LABELS = {"core", "centre_stop"}
LIDAR_LABELS = {"chair", "first_chair", "low", "first_low"}


def admitted(cost):
    return 0 <= cost < TTL_US


def chair_supports(boxes, points):
    """The direction-free part of geometry.object_support for every chair box.
    A zero origin keeps the median point exact in "xz"."""
    return [p for box in boxes if box[0] == "chair"
            if (p := geometry.object_support(box, *points, np.zeros(2), None))]


def place(support, origin, direction):
    """geometry.object_support's result for this camera position and lane direction."""
    point = np.array(support["xz"])
    forward = float(point @ direction) if direction is not None else None
    side = float(point @ [-direction[1], direction[0]]) if direction is not None else None
    return {"label": support["label"], "xz": (origin + point).tolist(), "cells": support["cells"],
            "range": forward, "lateral": side, "box": support["box"]}


def select(chairs, sample, origin, optical, direction):
    """One chair in the 80 cm lane that agrees with the ordinary range, as in
    geometry.extract and replay_turns.localize."""
    lane = [c for p in chairs if (c := place(p, origin, direction))["range"] is not None
            and .75 <= c["range"] <= 2 and abs(c["lateral"]) <= .4]
    if len(lane) != 1 or sample["state"] != "OBSTACLE" or abs(lane[0]["range"] - sample["range_m"]) > .4:
        return None
    chair = lane[0]
    chair["optical_side"] = float((np.array(chair["xz"]) - origin) @ [-optical[1], optical[0]])
    return chair


def tracking_ok(sample):
    # These exports have no tracking status. The trial assumes a continuing
    # pose stream for simulated depth failures, never for reported tracking loss.
    return sample["t_us"] >= 0 and sample.get("tracking", "normal") == "normal"


def stage3(samples, floor, chairs, costs, *, keep_pose=False):
    """geometry.extract's heading and chair on the admitted ticks. None for a skipped tick."""
    history = deque()
    last_axis = None
    result = []
    for s, cells, supports, cost in zip(samples, floor, chairs, costs, strict=True):
        item = None if cost == SKIP else dict(frame=s["frame"], t_us=s["t_us"], chair=None,
                                               heading="unavailable", floor_cells=0)
        result.append(item)
        if cost == SKIP and not keep_pose:
            continue
        depth = admitted(cost)
        pose = np.array(s["pose"]).reshape(4, 4, order="F")
        origin, optical = pose[[0, 2], 3], -pose[[0, 2], 2]
        if ((not depth and not keep_pose) or (keep_pose and not tracking_ok(s)) or
                (depth and (s["state"] == "UNAVAILABLE" or s["floor_m"] is None)) or
                not np.isfinite(pose).all() or np.linalg.norm(optical) < .1):
            history.clear()
            continue
        optical = optical / np.linalg.norm(optical)
        if keep_pose and history:
            # Use the post-turn estimator's discontinuity limits on both
            # sides of a gap. geometry.heading also expires gaps over 250 ms.
            if s["t_us"] <= history[-1][0]:
                history.clear()
                continue
            if np.linalg.norm(origin - history[-1][1]) > .50 or not within(optical, last_axis, 45):
                history.clear()
        last_axis = optical
        direction, heading = geometry.heading(history, s["t_us"], origin, optical)
        if not depth:
            continue
        item["heading"] = heading
        item["floor_cells"] = cells
        if cells >= 8:
            item["chair"] = select(supports, s, origin, optical, direction)
    return result


def gate_inputs(packet, schedules):
    return dict(rotation=packet["rotation"], schedules=schedules,
                samples=[{k: s[k] for k in GATE_KEYS} for s in packet["frames"]])


def run_dart(driver, payload):
    dart = shutil.which("dart")
    if not dart:
        raise ValueError("Dart SDK required for the Stage 2 gates and the ChairPair check")
    result = subprocess.run([dart, str(driver)], input=json.dumps(payload, allow_nan=False),
                            text=True, stdout=subprocess.PIPE, check=True)
    return json.loads(result.stdout)


def turns(samples, rows, features, gates, chairs, *, keep_pose=False):
    """replay_turns.measure on the observed ticks. Returns ticks and ChairPair inputs."""
    estimator = TurnHeading()
    ticks, pairing = [], []
    previous_low = False
    for s, row, feat, gate, supports in zip(samples, rows, features, gates, chairs, strict=True):
        # Missing depth can update motion only. Discard the estimate on
        # that tick, even if it would otherwise be a valid travel direction.
        pose_only = keep_pose and (gate is None or gate[0]["reason"] in ("injected_gap", "stale"))
        if pose_only:
            estimator.observe(s["t_us"], s["pose"], tracking_ok(s))
        if gate is None:
            if feat is not None:
                raise ValueError("A skipped tick produced a feature")
            continue
        fast, decision = gate
        rate = dict(fast, frame=s["frame"], t_us=s["t_us"])
        if decision is not None:
            decision = dict(decision, frame=s["frame"], t_us=s["t_us"])
        now = s["t_us"]
        origin = np.array(s["pose"][12:15:2])
        optical = -np.array(s["pose"][8:11:2])
        valid = feat["heading"] != "unavailable" and not rate["unavailable"]
        estimate = None if pose_only else estimator.observe(now, s["pose"], valid)
        if valid:
            optical /= np.linalg.norm(optical)
        travel = estimate.travel if estimate else None
        paused = estimate is not None and estimate.reason == "paused_view"
        base = {k: feat[k] for k in ("frame", "t_us", "floor_cells", "heading", "chair")}
        moving = dict(base, heading="unavailable", chair=None)
        stopped = moving.copy()
        if (travel is not None or paused) and feat["floor_cells"] >= 8:
            direction = optical if paused else travel
            chair = select(supports, s, origin, optical, direction)
            if paused:
                stopped.update(heading="stationary", chair=chair)
            else:
                moving.update(heading="travel", chair=chair)
        pairing.append({"rate": rate, "features": [base, moving, stopped]})
        low = False
        if travel is not None and s["low_xzr"] and feat["floor_cells"] >= 8:
            rel = s["low_xzr"][:2] - origin
            low = bool(inside(rel, optical) and inside(rel, travel))
        pair = (low and previous_low and rate["reason"] == "lowPair"
                and rate["support_frame"] == ticks[-1]["frame"] and row["observation"] == "ahead")
        previous_low = low
        ticks.append(dict(frame=s["frame"], sample=s, row=row, feature=feat, rate=rate,
                          decision=decision, turn_low=pair))
    return ticks, pairing


def labels(ticks, pairs, camera):
    """replay_turns.supports, moving_and_paused stream, for one schedule.
    camera maps a frame to its camera-only label, kept on every tick. Returns frame -> label."""
    result = dict(camera)
    for tick, (control, moving, stopped) in zip(ticks, pairs, strict=True):
        frame, sample, decision = tick["frame"], tick["sample"], tick["decision"]
        if frame in camera:
            continue
        if (decision is not None and decision["metric"] == "hazard_low_obstacle"
              and sample["low_in_travel"] is True):
            source = "low"  # path_low_added: no camera cue on this depth tick
        elif control:
            source = "chair"  # the Stage 3 supplement, added only without a primary cue
        else:
            source = "-"
        if source == "-":
            row = dict(tick["row"], support="-")
            probes = low_probes(row, sample, tick["feature"], tick["rate"], decision)
            if {"faster_pair", "stationary_pair"} & set(probes) or tick["turn_low"]:
                source = "first_low"
            elif moving or stopped:
                source = "first_chair"
        if source != "-":
            result[frame] = source
    return result


def supplement(original, motion):
    """Keep every original label. New evidence can only start an episode.

    Both streams independently passed the same depth gates. A short history
    may already localize a chair on a new leg while the longer one still
    includes the turn. Never splice the two streams to form a pair.
    """
    result = original.copy()
    for frame, label in motion.items():
        if label in LIDAR_LABELS and frame not in result:
            result[frame] = "first_chair" if label in ("chair", "first_chair") else "first_low"
    return result
