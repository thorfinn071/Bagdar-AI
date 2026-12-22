"""Causal additions to the development trajectory replay. No device output."""
from dataclasses import dataclass
from math import dist, isfinite

from trajectory_warning import TTL_US

PHRASE_US = 1_500_000
REARM_US = 2_000_000


@dataclass(frozen=True)
class Reading:
    """Single admitted tick. The host strips missing and expired inputs."""
    sparse: bool = False
    camera_hit: bool = False
    centre_stop: bool = False
    emergency: bool = False
    # Ordinary metric returns only. Neither camera range nor a low-patch
    # estimate may stand in for a valid ordinary return.
    metres: float | None = None
    floor: float | None = None
    pose: tuple = ()

    def measured(self):
        return (self.metres is not None and .75 <= self.metres <= 2.0
                and self.floor is not None and .4 <= self.floor <= 1.8)


def same_view(a, b):
    # Limit cue reuse to a small translation and about 10 degrees per
    # camera axis. This is only a veto, never proof of object identity.
    return (len(a) == len(b) == 16 and all(map(isfinite, a)) and all(map(isfinite, b))
            and dist(a[12:15], b[12:15]) <= .40
            and all(sum(a[j]*b[j] for j in range(i, i+3)) >= .985 for i in (0, 4, 8)))


class Recovery:
    """Separate instance per recording and schedule. Times in microseconds."""

    def __init__(self):
        self.neutral_due = self.closing_at = None
        self.last = self.last_done = self.last_valid = None
        self.previous = self.camera = self.centre = None
        self.warning = self.start_range = self.recovered_at = None
        self.sparse_start = self.reminder = None

    def update(self, source, now, reading, original):
        if (source < 0 or now < source or (self.last is not None and
                (source <= self.last or source < self.last_done))):
            raise ValueError("Invalid worker clock")
        self.last, self.last_done = source, now
        if now - source >= TTL_US:
            reading = None
        if reading is None:
            self.previous = self.camera = self.centre = None
        else:
            if self.last_valid is not None and source - self.last_valid >= TTL_US:
                self.recovered_at = source
                self.previous = self.camera = self.centre = None
            self.last_valid = source
            if reading.centre_stop:
                self.centre = source

        paired = (self.previous is not None and reading is not None and reading.measured()
                  and now - self.previous[0] < TTL_US
                  and same_view(self.previous[1].pose, reading.pose)
                  and 0 <= self.previous[1].metres - reading.metres <= .20
                  and abs(self.previous[1].floor - reading.floor) <= .05)
        self.previous = (source, reading) if reading and reading.measured() else None
        # Camera observations arrive every other ordinary tick. Require a
        # current hit as well as the already confirmed, dispatched Core stop.
        camera_pair = (reading is not None and self.camera is not None and
                       now - self.camera[0] < TTL_US and same_view(self.camera[1], reading.pose))
        if reading and reading.camera_hit:
            self.camera = source, reading.pose
        if self.sparse_start and reading and not same_view(self.sparse_start[1], reading.pose):
            self.sparse_start = None

        if original == "WARNING":
            self.neutral_due = self.closing_at = None
            # Preserve the underlying request in the trace. When the same
            # generic stop is still playing, a fresh centred confirmation
            # need not restart it. This does not infer object identity.
            if (self.sparse_start is not None and now - self.sparse_start[0] < 600_000
                    and self.centre is not None and self.centre > self.sparse_start[0]
                    and now - self.centre < TTL_US
                    and reading is not None):
                self.sparse_start = None
                return "-", "already_speaking"
            self.sparse_start = None
            self.warning = now
            self.start_range = reading.metres if reading and reading.measured() else None
            self.recovered_at = None
            return original, "baseline"
        if (reading and reading.measured() and self.start_range is not None
                and self.start_range >= 1.5 and reading.metres <= 1.5
                and self.start_range - reading.metres >= .40):
            self.closing_at = source
        # UNKNOWN only means that the side cannot be determined. Neither
        # this scheduling history nor an outage can generate a stop.
        if original == "UNKNOWN":
            if self.reminder is not None and now - self.reminder < PHRASE_US:
                self.neutral_due = self.reminder + PHRASE_US
                return "-", "warning_active"
            if (reading is None and self.closing_at is not None
                    and self.last_valid is not None and now - self.last_valid >= TTL_US
                    and now - self.warning < REARM_US and now - self.closing_at < PHRASE_US):
                self.neutral_due = now + PHRASE_US
                return "-", "hold_unknown"
        if original != "-":
            self.neutral_due = None
            self.sparse_start = None
            return original, "baseline"

        if (reading and self.warning is None and reading.sparse and camera_pair and reading.camera_hit
                and reading.centre_stop and reading.emergency):
            # Only the camera supplies a warning. Sparse depth supplies no
            # positive evidence, metric range or directional information.
            self.warning = now
            self.sparse_start = now, reading.pose
            return "WARNING", "camera_stop"

        # After an outage, a late initial warning can keep the normal
        # 2 s renewal timer closed while the surface is getting closer.
        # Require two NEW returns, a matching current camera stop and
        # enough time for the previous warning to complete.
        if (reading and self.warning is not None and self.start_range is not None
                and PHRASE_US <= now - self.warning < REARM_US
                and self.recovered_at is not None and now - self.recovered_at < TTL_US
                and paired and reading.camera_hit and reading.centre_stop
                and reading.metres <= 1.15 and self.start_range - reading.metres >= .50):
            self.warning = self.reminder = now
            self.neutral_due = now + PHRASE_US if self.neutral_due is not None else None
            self.start_range = self.recovered_at = None
            return "WARNING", "reacquired"
        # The original neutral cue asserts only uncertainty. As in the
        # baseline it can run on a timely "unavailable" tick. No expired
        # result can release a queued cue, and silent gaps have no ticks.
        if self.neutral_due is not None and now >= self.neutral_due and now - source < TTL_US:
            self.neutral_due = None
            return "UNKNOWN", "resume_unknown"
        return original, "baseline"
