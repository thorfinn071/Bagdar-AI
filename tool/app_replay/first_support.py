"""First-warning candidates from two fresh observations. Development replay only.

The pose stream supplies directions only. Depth confirmation belongs to the
schedule-specific Dart gates and the ordinary worker. No target or route inputs.
"""
from collections import deque

import numpy as np

import fault_labels as labels
import stage3_features as geometry
from turn_heading import inside, within

WINDOW_US = 1_600_000


def disrupted(samples, costs):
    """Arm only after a missing result or a broken 250 ms pairing window.

    The estimate is supplemental for at most one pose window. Each decision
    sees the current delivery time and earlier arrivals only.
    """
    last = fault = None
    active = set()
    for sample, cost in zip(samples, costs, strict=True):
        now = sample["t_us"]
        if not labels.admitted(cost):
            fault = now
        else:
            if last is not None and now + cost - last > labels.TTL_US:
                fault = now
            if fault is not None and 0 <= now + cost - fault <= WINDOW_US:
                active.add(sample["frame"])
        last = now
    return active


def recovery(samples, costs):
    """End recovery on a fresh observation without a positive return.

    A stationary view can help only on the first pair after a gap too
    long to bridge. Do not re-use evidence from before that outage.
    """
    active = disrupted(samples, costs)
    last = previous = resumed = None
    recovering = False
    eligible, still = set(), set()
    for s, cost in zip(samples, costs, strict=True):
        now, frame = s["t_us"], s["frame"]
        if not labels.admitted(cost):
            resumed = None
            recovering = True
            previous = now
            continue
        if s["state"] != "OBSTACLE" and not s["low_xzr"]:
            last = resumed = None
            recovering = False
        else:
            if previous is not None and now + cost - previous > labels.TTL_US:
                recovering = True
            if recovering and frame in active:
                eligible.add(frame)
            if resumed is not None and frame in eligible:
                still.add((resumed, frame))
            resumed = frame if last is not None and now - last >= labels.TTL_US else None
            last = now
        previous = now
    return eligible, still


def side(point, axis):
    return float(point @ [-axis[1], axis[0]])


def fit(history, minimum_progress, residual, *, centered=False):
    """Fit horizontal translation against capture time, with a straightness check."""
    now, origin, optical = history[-1]
    if any(not within(a, optical, 10) for _, _, a in history):
        return None
    xy = np.array([p - origin for _, p, _ in history])
    t = np.array([us - now for us, _, _ in history])
    velocity = (t - t.mean()) @ xy
    length = np.linalg.norm(velocity)
    if not length:
        return None
    direction = velocity / length
    steps = np.diff(xy, axis=0) @ direction
    across = xy @ [-direction[1], direction[0]]
    offset = float(across.mean()) if centered else 0.
    if (not within(direction, optical, 20) or -xy[0] @ direction < minimum_progress
            or steps[-1] < .01 or np.count_nonzero(steps > .01) < 2
            or max(abs(across - offset)) > residual):
        return None
    return direction, offset


class View:
    """Independent long and short fits, and a stationary camera view."""

    def __init__(self):
        self.history = deque()

    def observe(self, sample, *, require_progress=True):
        pose = np.asarray(sample["pose"], dtype=float)
        now = sample["t_us"]
        empty = (None, None, None)
        h = self.history
        if (not labels.tracking_ok(sample) or pose.shape != (16,) or not np.isfinite(pose).all()
                or not .1 <= np.linalg.norm(pose[8:11:2]) <= 1.001):
            h.clear()
            return None, None, empty
        origin = pose[12:15:2]
        optical = -pose[8:11:2] / np.linalg.norm(pose[8:11:2])
        if h:
            t, last, axis = h[-1]
            if now <= t:
                h.clear()
                return None, None, empty
            if now - t >= labels.TTL_US or np.linalg.norm(origin - last) > .50 or not within(optical, axis, 20):
                h.clear()
        h.append((now, origin, optical))
        while now - h[0][0] > WINDOW_US:
            h.popleft()
        if now - h[0][0] < 400_000:
            return origin, optical, empty
        start = next(i for i in range(len(h)-1, -1, -1) if now - h[i][0] >= 400_000)
        recent = list(h)[start:]
        positions = np.stack([p for _, p, _ in recent])
        if (np.linalg.norm(positions[:, None] - positions, axis=2).max() <= .05
                and all(within(a, optical, 10) for _, _, a in recent)):
            return origin, optical, (None, None, optical)
        long = fit(h, .30, .12) if now - h[0][0] >= 800_000 and len(h) >= 5 else None
        short = fit(recent, .15, .08)
        # A long fit can still be moving after the phone has nearly stopped.
        if require_progress and (origin - positions[0]) @ optical < .10:
            long = None
        return origin, optical, (long and long[0], short and short[0], None)

    def settled_lane(self):
        """A straight fit after rotation settles. Require the object to be
        inside both the fitted lane and its parallel through the phone."""
        if not self.history:
            return None
        now, _, optical = self.history[-1]
        leg = []
        for t, p, axis in reversed(self.history):
            if not within(axis, optical, 10):
                break
            leg.append((t, p, axis))
        if len(leg) < 5 or now - leg[-1][0] < 800_000:
            return None
        leg.reverse()
        return fit(leg, .30, .12, centered=True)


def chair_face(boxes, points, optical, measured):
    """Find a measured front patch of one independently centered chair.

    The median of the chair interior can be on the backrest. Require an
    actual cluster near the ordinary depth return, in the middle half of
    the box width and inner 80% of its height. Never clip a side chair to
    the lane to manufacture a centered detection.
    """
    supports = labels.chair_supports(boxes, points)
    centered = [c for c in supports if abs(side(np.array(c["xz"]), optical)) <= .20
                and abs(np.array(c["xz"]) @ optical - measured) <= .20]
    if len(centered) != 1:
        return None
    chair = centered[0]
    left, top, right, bottom = chair["box"]
    dx, dy = (right - left) / 4, (bottom - top) / 10
    xz, height, valid = points
    distance = xz @ optical
    mask = (valid & (height >= .15) & (height <= 1.30) &
            (1 - geometry.V >= left + dx) & (1 - geometry.V <= right - dx) &
            (geometry.U >= top + dy) & (geometry.U <= bottom - dy) &
            (distance >= .75) & (distance <= 2) & (abs(distance - measured) <= .10))
    if geometry.cells(mask) < 8:
        return None
    centre = np.median(xz[mask], axis=0)
    patch = mask & (np.square(xz - centre).sum(axis=2) <= .20 ** 2)
    cells = geometry.cells(patch)
    if cells < 8 or patch.sum() < mask.sum() * .5:
        return None
    point = np.median(xz[patch], axis=0)
    if abs(side(point, optical)) > .20 or np.linalg.norm(point - chair["xz"]) > .20:
        return None
    return dict(chair, xz=point.tolist(), cells=cells)


def candidates(sample, floor, view, face, settled=None):
    """Stateless depth features. A rejected tick never reaches the pair checks."""
    origin, optical, axes = view
    base = dict(frame=sample["frame"], t_us=sample["t_us"], heading="unavailable", chair=None, floor_cells=0)
    chairs = [base] * 3
    low = None
    if origin is None or floor < 8 or sample["state"] == "UNAVAILABLE":
        return chairs, low
    if face is not None:
        for i, axis in enumerate(axes):
            if axis is None:
                continue
            chair = labels.select([face], sample, origin, optical, axis)
            if chair:
                chairs[i] = dict(base, chair=chair, floor_cells=floor,
                                 heading="stationary" if i == 2 else "travel")
    if sample["low_xzr"]:
        point = np.array(sample["low_xzr"][:2])
        rel = point - origin
        if inside(rel, optical) and abs(side(rel, optical)) <= .20:
            low = (point, origin, axes[:2], settled)
    return chairs, low


def low_pair(previous, current, rate):
    """Check the same two world points against the current travel lane."""
    if (not previous or current is None or rate["reason"] != "lowPair"
            or rate["support_frame"] != previous[0] or rate["unavailable"]):
        return False
    point, origin, axes, settled = current
    points = (point - origin, previous[1] - origin)
    if any(axis is not None and all(inside(p, axis) for p in points) for axis in axes):
        return True
    if settled is None:
        return False
    axis, offset = settled
    return all(inside(p, axis) and abs(side(p, axis) - offset) <= .40 for p in points)


def observations(samples, gate, data):
    """Keep motion independent. Pair only sensor inputs the scheduled gate accepted."""
    previous = None
    run, lows = [], set()
    for sample, entry, (chairs, low) in zip(samples, gate, data, strict=True):
        if entry is None:
            continue
        frame = sample["frame"]
        rate = dict(entry[0], frame=frame, t_us=sample["t_us"])
        if rate["unavailable"]:
            chairs = [dict(frame=frame, t_us=sample["t_us"], heading="unavailable",
                           chair=None, floor_cells=0)] * 3
            low = None
        if low_pair(previous, low, rate):
            lows.add(frame)
        previous = (frame, low[0]) if low else None
        run.append(dict(rate=rate, features=chairs))
    return run, lows
