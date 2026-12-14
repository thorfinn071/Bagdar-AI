"""Causal post-turn estimates for the development replay. No scene or object inputs."""

from collections import deque
from dataclasses import dataclass
from math import cos, radians

import numpy as np


def within(a, b, degrees):
    return float(a @ b) >= cos(radians(degrees))


@dataclass(frozen=True)
class Estimate:
    reason: str
    # Only a moving phone has a travel direction. A paused view can be
    # evaluated separately as a stationary inspection.
    travel: np.ndarray | None = None


class TurnHeading:
    """Look for a settled view and fresh translation along the outgoing leg."""

    def __init__(self):
        self.history = deque()

    def observe(self, now, pose, available):
        matrix = np.asarray(pose, dtype=float).reshape((4, 4), order="F")
        origin = matrix[[0, 2], 3]
        optical = -matrix[[0, 2], 2]
        if (not available or not np.isfinite(matrix).all() or
                np.linalg.norm(optical) < .1 or now < 0):
            self.history.clear()
            return Estimate("unavailable")
        optical /= np.linalg.norm(optical)
        if self.history:
            gap = now - self.history[-1][0]
            if gap <= 0:
                self.history.clear()
                return Estimate("out_of_order")
            if (gap > 250_000 or np.linalg.norm(origin - self.history[-1][1]) > .50
                    or not within(optical, self.history[-1][2], 45)):
                self.history.clear()
        self.history.append((now, origin, optical))
        # A turn can take longer than a step. Older axes only indicate
        # rotation, never the direction of the current translation.
        while now - self.history[0][0] > 2_000_000:
            self.history.popleft()
        if all(within(axis, optical, 25) for _, _, axis in self.history):
            return Estimate("no_recent_turn")

        # Use the uninterrupted suffix facing the new corridor. Never fit
        # through the corner or reuse a previous successful estimate.
        leg = []
        for t, position, axis in reversed(self.history):
            if now - t > 1_250_000 or not within(axis, optical, 45):
                break
            leg.append((now - t, position, axis))
            # Keep only the last crossing into the exit sector. A short
            # pan after a stop cannot borrow the preceding straight walk.
            if not within(axis, optical, 25):
                break
        if leg[-1][0] < 400_000:
            return Estimate("short_exit")
        recent = next(i for i, (age, _, _) in enumerate(leg) if age >= 400_000)
        if any(not within(axis, optical, 10) for _, _, axis in leg[:recent + 1]):
            return Estimate("rotating")

        positions = np.array([p for _, p, _ in leg[:recent + 1]])
        if np.linalg.norm(positions[:, None] - positions, axis=2).max() <= .05:
            # A pan in place supplies no evidence of a change of route.
            approach = origin - leg[-1][1]
            length = np.linalg.norm(approach)
            if length >= .10 and within(approach / length, optical, 30):
                return Estimate("paused_view")
            return Estimate("insufficient_progress")

        fit = np.array([p for age, p, _ in leg if age <= 850_000])
        delta = origin - fit[-1]
        if delta @ optical < .15 or (origin - positions[-1]) @ optical < .05:
            return Estimate("insufficient_progress")
        if np.count_nonzero((fit[:-1] - fit[1:]) @ optical > .01) < 2:
            return Estimate("single_step")
        travel = delta / np.linalg.norm(delta)
        if not within(travel, optical, 20):
            return Estimate("disagreement")
        if np.max(np.abs((fit - origin) @ [-travel[1], travel[0]])) > .08:
            return Estimate("curved")
        return Estimate("travel", travel)


def inside(point, direction):
    """Test the measured patch against one 80 cm lane."""
    return (.75 <= point @ direction <= 2 and
            abs(point @ [-direction[1], direction[0]]) <= .40)


def blended_direction(travel, optical):
    """Diagnostic bisector only after validated travel. Never infer motion from yaw alone."""
    if travel is None or not within(travel, optical, 20):
        return None
    combined = travel + optical
    return combined / np.linalg.norm(combined)
