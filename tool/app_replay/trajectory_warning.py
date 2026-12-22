"""Replay-only first warning for a low patch outside the camera-axis lane."""
from dataclasses import dataclass
from math import hypot, isfinite

TTL_US = 250_000


@dataclass(frozen=True)
class Patch:
    x: float
    z: float
    near: float
    lateral: float
    cells: int
    optical: float

    def eligible(self, radius):
        # Reserve the outer lane for uncertain, possibly adjacent surfaces.
        # In the near zone, leave the existing warning sequence in charge.
        return (all(map(isfinite, (self.x, self.z, self.near, self.lateral, self.optical)))
                and 1.5 < self.near <= 2.5 and abs(self.lateral) <= radius
                and abs(self.optical) > .40 and self.cells >= 8)


class TrajectoryWarning:
    """One initial supplement per approach. Always pass through ordinary cues.

    Instantiate per recording and schedule. No route labels, target coordinates,
    future poses, or predicted speech times are inputs to this policy.
    """
    def __init__(self, radius=.20):
        if not 0 < radius <= .40:
            raise ValueError("Invalid lane radius")
        self.radius = radius
        self.last = None
        self.pending = None
        self.finished = False

    def update(self, source, now, patch, camera_empty, ordinary):
        if source < 0 or (self.last is not None and source <= self.last):
            raise ValueError("Invalid source clock")
        if self.last is not None and source - self.last >= TTL_US:
            self.pending = None
        self.last = source
        if self.finished or ordinary != "-":
            self.finished = True
            return ordinary
        if (not 0 <= now - source < TTL_US or not camera_empty or patch is None
                or not patch.eligible(self.radius)):
            self.pending = None
            return "-"
        if self.pending:
            first, since, count = self.pending
            # Match to the initial point to prevent incremental drift.
            if hypot(first.x - patch.x, first.z - patch.z) <= .10:
                self.pending = first, since, count + 1
                if count >= 2 and source - since >= 200_000 and first.near - patch.near >= .05:
                    self.finished = True
                    return "WARNING"
                return "-"
        self.pending = patch, source, 1
        return "-"
