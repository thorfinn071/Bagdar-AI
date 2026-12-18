package com.example.bagdar.capture

import org.junit.Assert.*
import org.junit.Test

class ApproachSpeedTrialTest {
    private val empty = LaneObservation(LaneState.NO_OBSERVATION, "test", 1.2f, .9f)

    private fun sample(
        trial: ApproachSpeedTrial, ms: Long, speed: Float = 1f, range: Float = 2.2f,
        side: Float = 0f, ok: Boolean = true, chair: Boolean = false, match: Boolean = true,
        ordinary: LaneObservation = empty, pan: Boolean = false, stopAtMs: Long = ms,
    ): ApproachEstimate {
        val pose = FloatArray(16) { if (it % 5 == 0) 1f else 0f }
        pose[14] = -speed * stopAtMs / 1000f
        if (pan) {
            pose[8] = -1f
            pose[10] = 0f
        }
        val worldZ = -speed * .5f - range
        val ahead = pose[14] - worldZ
        val longer = if (chair) empty.copy(state = LaneState.OBSTACLE, nearRangeM = ahead)
            else empty.copy(lowObstacle = LowObstacleEvidence(side, worldZ, ahead, 12))
        return trial.observe(1L + ms * 1_000_000, pose, ok, ordinary, longer,
            if (chair && match) side else null, if (chair && match) worldZ else null)
    }

    private fun approach(speed: Float = 1f, side: Float = 0f, chair: Boolean = false): ApproachSpeedTrial {
        val trial = ApproachSpeedTrial()
        for (ms in 0L..400L step 100) {
            assertFalse(sample(trial, ms, speed, side = side, chair = chair).admits(0))
        }
        return trial
    }

    @Test fun sameLowPatchHasDifferentTimesAndOnlyFastApproachAdvances() {
        for (speed in listOf(.5f, 1f, 1.5f)) {
            val estimate = sample(approach(speed), 500, speed)
            assertEquals(speed.toDouble(), estimate.speedMps!!, .0001)
            assertEquals(2.2 / speed, estimate.seconds!!, .0001)
            assertTrue(estimate.admits(0))
            assertEquals(speed > .5f, estimate.admits(2500))
        }
    }

    @Test fun chairNeedsTwoMatchingDepthSupportedCentres() {
        assertTrue(sample(approach(chair = true), 500, chair = true).admits(2500))
        assertNull(sample(approach(chair = true), 500, chair = true, match = false).seconds)
        assertNull(sample(approach(), 500, chair = true).seconds)
        assertNull(sample(approach(), 500, side = .25f).seconds)
        assertNull(sample(approach(side = .5f), 500, side = .5f).seconds)
    }

    @Test fun timeToDistanceMarkUsesCurrentSpeedAndSameMeasuredPoint() {
        val estimate = sample(approach(.5f), 500, .5f)
        assertFalse(estimate.admits(1500))
        assertFalse(estimate.admits(1000, 1.5))
        assertTrue(estimate.admits(1500, 1.5))
    }

    @Test fun unknownDepthClockDiscontinuityOrPanBreaksContinuity() {
        val t = approach()
        assertNull(sample(t, 500, ok = false).seconds)
        assertNull(sample(t, 600).seconds)
        assertNull(sample(approach(), 650).seconds)
        assertNull(sample(approach(), 400).seconds)
        assertNull(sample(approach(), 350).seconds)
        assertNull(sample(approach(), 500, pan = true).seconds)
        assertNull(sample(approach(), 500, ordinary = LiveDepthLane.unavailable("test")).seconds)
    }

    @Test fun stoppedOrRecedingCannotBorrowApproachSpeed() {
        assertNull(sample(approach(0f), 500, speed = 0f).seconds)
        assertNull(sample(approach(-1f), 500, speed = -1f).seconds)
        val trial = approach()
        for (ms in 500L..700L step 100) assertNull(sample(trial, ms, stopAtMs = 400).seconds)
    }

    @Test fun existingNearEvidenceCannotBeReplacedByExtendedLane() {
        val existing = empty.copy(lowObstacle = LowObstacleEvidence(0f, -1.8f, 1.3f, 12))
        assertFalse(sample(approach(), 500, ordinary = existing).admits(0))
        assertFalse(sample(approach(), 500, range = 2f).admits(0))
    }

    @Test fun shortIntervalsCanRepresentForwardMotionUnderOneCentimetre() {
        val fixed = ApproachSpeedTrial()
        val scaled = ApproachSpeedTrial(scaleStepByTime = true)
        for (ms in 0L..464L step 16) {
            assertNull(sample(fixed, ms, speed = .5f).seconds)
            sample(scaled, ms, speed = .5f)
        }
        assertTrue(sample(scaled, 480, speed = .5f).admits(2000, 1.5))
        assertNull(sample(scaled, 496, speed = .5f, stopAtMs = 480).seconds)
        assertNull(sample(scaled, 512, speed = .5f, stopAtMs = 479).seconds)
    }

    @Test fun scalingPreservesLongerIntervalsAndStillResetsOnMissingDepth() {
        val fixed = ApproachSpeedTrial()
        val scaled = ApproachSpeedTrial(scaleStepByTime = true)
        for (ms in 0L..800L step 100) {
            assertEquals(sample(fixed, ms), sample(scaled, ms))
        }
        assertNull(sample(scaled, 820, ok = false).seconds)
        assertNull(sample(scaled, 840).seconds)
    }
}
