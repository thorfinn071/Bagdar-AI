"""Causal speech scheduling after supplemental first warnings. Replay only."""
from dataclasses import dataclass
from math import dist, isfinite

from warning_recovery import PHRASE_US, REARM_US, TTL_US


@dataclass(frozen=True)
class Observation:
    metres: float | None
    chair: tuple | None = None  # independently measured face in world XZ
    view: tuple | None = None
    track: int | None = None


def same_face(anchor, current):
    """A match can veto a reminder only. It cannot generate a warning."""
    if (anchor.track is None or current.track != anchor.track
            or not anchor.chair or not current.chair or not anchor.view or not current.view):
        return False
    return (dist(anchor.chair, current.chair) <= .10
            and dist(anchor.view, current.view) <= .175)  # about 10 degrees


class FollowUp:
    """One episode per supplemental start. Ordinary and urgent warnings take priority."""

    def __init__(self, *, combine=True, defer=True):
        self.combine, self.defer = combine, defer
        self.last = self.started = self.start_m = self.due = None
        self.anchor = self.partner = self.last_face = self.recent = None
        self.spoke_unknown = self.combined = False

    def _start(self, now, reading, support):
        self.started = self.start_m = self.due = self.recent = None
        self.anchor = self.partner = self.last_face = None
        self.spoke_unknown = self.combined = False
        if (support in ("first_chair", "first_low") and reading and reading.metres is not None
                and 1.15 < reading.metres <= 2):
            self.started, self.start_m = now, reading.metres
            if self.combine and support == "first_chair" and same_face(reading, reading):
                self.anchor, self.last_face = reading, now

    def _matches(self, source, now, reading):
        # A missing result breaks the pair. Keep the original position only
        # as a veto, never as one of the two fresh measurements.
        prior, self.partner = self.partner, None
        if self.anchor is None or reading is None:
            return False
        if (reading.track != self.anchor.track or reading.metres is None
                or not 1.15 < reading.metres <= 2 or now - self.last_face >= 1_000_000
                or reading.chair and not same_face(self.anchor, reading)):
            self.anchor = None
            return False
        if not same_face(self.anchor, reading):
            return False
        self.partner, self.last_face = (source, reading), now
        return (prior is not None and 0 < now - prior[0] < TTL_US
                and same_face(prior[1], reading) and abs(prior[1].metres - reading.metres) <= .20)

    def _approaching(self, now, reading):
        if not self.defer or self.recent is None:
            return False
        source, metres = self.recent
        # On missing input, reserve time only if a recent measurement was
        # still outside the 1 m near-warning threshold.
        return (now - source < TTL_US and 0 < metres <= 1.5
                and self.start_m - metres >= .40 and (reading is not None or metres > 1.0))

    def update(self, source, now, reading, cue, *, support=None, protected=False):
        if source < 0 or now < source or (self.last is not None and source < self.last):
            raise ValueError("Invalid speech clock")
        self.last = now
        if now - source >= TTL_US:
            reading = None
        if self.started is not None and now - self.started > 5_000_000 and self.due is None:
            self._start(now, None, None)
        if reading is not None:
            self.recent = ((source, reading.metres) if reading.metres is not None
                           and isfinite(reading.metres) else None)
        match = self._matches(source, now, reading)
        if cue == "WARNING":
            if (not protected and match and not self.combined
                    and REARM_US <= now - self.started < 2 * PHRASE_US):
                self.anchor = None
                self.combined = True
                return "-", "same_chair"
            pending = self.due is not None
            self._start(now, reading, support if not protected else None)
            return cue, "warning_preempts_pending" if pending else "pass"
        if cue not in ("-", "UNKNOWN"):
            self._start(now, None, None)
            return cue, "pass"
        if cue == "UNKNOWN" and self.started is not None:
            if self.combined and self.spoke_unknown:
                self._start(now, None, None)
                return "-", "already_reported_unknown"
            if self.due is None and self._approaching(now, reading):
                self.due = now + PHRASE_US
                return "-", "pending_unknown"
            if self.due is None:
                self.spoke_unknown = True
        if self.due is not None:
            if now >= self.due and now - source < TTL_US:
                self.due = None
                self.spoke_unknown = True
                return "UNKNOWN", "resume_unknown"
            if cue == "UNKNOWN":
                return "-", "pending_unknown"
        return cue, "pass"
