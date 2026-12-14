package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ForwardWarningTrialTest {
    private val pose = FloatArray(16) { if (it % 5 == 0) 1f else 0f }
    private val trial = ForwardWarningTrial()
    private val obstacle = LaneObservation(LaneState.OBSTACLE, "test", 1.1f, .95f, 16, 1.7f)
    private val low = LaneObservation(LaneState.NO_OBSERVATION, "test", 1.1f, .95f,
        lowObstacle = LowObstacleEvidence(0f, -1.7f, 1.7f, 12))

    private fun tick(
        ms: Long, lane: LaneObservation = obstacle, confirmed: Boolean = false,
        offset: Float = 0f, confidence: Int = 255, x: Float = 0f, z: Float = 0f,
    ): ForwardTrialResult {
        val pixels = FloatArray(32)
        for (i in 0..15) {
            pixels[2*i] = i % 4 + offset
            pixels[2*i + 1] = (i / 4).toFloat()
        }
        val matrix = pose.copyOf().also { it[12] = x; it[14] = z }
        return trial.observe(ms * 1_000_000L + 1, lane, confirmed, matrix, 4,
            IntArray(16) { 1700 }, IntArray(16) { confidence }, pixels,
            floatArrayOf(100f,100f), floatArrayOf(1.5f,1.5f))
    }

    @Test fun twoFreshOrdinaryReturnsAloneDoNotEstablishAlignment() {
        assertFalse(tick(0).paired)
        assertTrue(tick(200).paired)
        assertTrue(tick(400).centred)
        assertEquals("edge_or_sparse", tick(500, offset = 20f).reason)
        assertFalse(tick(600, confidence = 199).centred)
    }

    @Test fun missingDepthDuplicateAndGapInvalidateSupport() {
        tick(0)
        assertFalse(tick(250).paired)
        assertTrue(tick(350).paired)
        assertFalse(tick(350).paired)
        assertFalse(tick(450).paired)
        assertFalse(tick(500, LiveDepthLane.unavailable("tracking")).close)
        assertFalse(tick(550).paired)
        assertFalse(tick(600, obstacle.copy(nearRangeM = 1.1f)).paired)
    }

    @Test fun closeFallbackNeedsAPositiveAndNeverConfirmsASingleLowReturn() {
        val close = low.copy(lowObstacle = low.lowObstacle!!.copy(nearRangeM = 1f))
        assertFalse(tick(0, close).close)
        assertTrue(tick(100, close, true).close)
        assertTrue(tick(200, obstacle.copy(nearRangeM = 1.5f)).close)
    }

    @Test fun raisedPatchNeedsAnObservedBackgroundAboveAndRejectsWalls() {
        val pixels = FloatArray(64)
        for (i in 0..31) {
            pixels[2 * i] = (i % 4).toFloat()
            pixels[2 * i + 1] = if (i < 16) 50f + i / 4 else 12f + i / 4
        }
        fun check(ms: Long, upper: Int) = trial.observe(ms * 1_000_000L + 1, obstacle, false,
            pose, 4, IntArray(32) { if (it < 16) 1700 else upper }, IntArray(32) { 255 },
            pixels, floatArrayOf(100f, 100f), floatArrayOf(1.5f, 1.5f))
        check(0, 3000)
        check(200, 3000)
        assertTrue(check(400, 3000).raisedPatch)
        assertFalse(check(500, 0).raisedPatch)
        assertFalse(check(600, 1700).raisedPatch)
    }

    @Test fun directionChangeAndOffAxisLowSupportRemainUncertain() {
        tick(0)
        tick(200, z = -.12f)
        assertTrue(tick(400, low, true, z = -.24f).centred)
        val side = low.copy(lowObstacle = low.lowObstacle!!.copy(worldX = .6f))
        assertEquals("off_axis_low", tick(500, side, true, z = -.3f).reason)
        assertEquals("uncertain_heading", tick(600, low, true, x = .28f, z = -.3f).reason)
    }

    @Test fun recentStopBridgesOnlyOneIntermediatePositive() {
        val stop = RecentCentreStop()
        assertFalse(stop.observe(1, pose, true, true, false))
        assertTrue(stop.observe(100_000_001, pose, false, false, true))
        assertFalse(stop.observe(150_000_001, pose, false, false, true))
        assertFalse(stop.observe(200_000_001, pose, true, true, true))
        assertFalse(stop.observe(300_000_001, pose, false, false, false))
        assertFalse(stop.observe(310_000_001, pose, false, false, true))
    }

    @Test fun freshAnalysisReplacesOlderStopAndPoseOrClockChangesRejectIt() {
        val stop = RecentCentreStop()
        stop.observe(1, pose, true, true, false)
        assertFalse(stop.observe(2, pose, true, false, true))
        assertFalse(stop.observe(3, pose, false, false, true))
        for (time in listOf(0L, 1L, 250_000_001L)) {
            val check = RecentCentreStop()
            check.observe(1, pose, true, true, false)
            assertFalse(check.observe(time, pose, false, false, true))
        }
        for (bad in listOf(pose.copyOf().also { it[12] = .21f },
            pose.copyOf().also { it[10] = .95f }, pose.copyOf().also { it[13] = Float.NaN })) {
            val check = RecentCentreStop()
            check.observe(1, pose, true, true, false)
            assertFalse(check.observe(100_000_001, bad, false, false, true))
        }
    }
}
