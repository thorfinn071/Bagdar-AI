package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.cos
import kotlin.math.sin

class LiveDepthLaneTest {
    private val width = 64
    private val height = 48
    private val focal = floatArrayOf(45f, 45f)
    private val center = floatArrayOf(32f, 24f)
    private val pose = floatArrayOf(
        1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 1f,
    )

    private fun scene(obstacleX: IntRange?, confidence: Int = 255, roll: Boolean = false,
                      laneDirection: FloatArray? = null): LaneObservation {
        val depths = IntArray(width * height)
        val coordinates = FloatArray(depths.size * 2)
        for (y in 0 until height) for (x in 0 until width) {
            val index = y * width + x
            val floorDepth = if (y > 24) (900f * 45 / (y - 24)).toInt() else 3500
            depths[index] = if (obstacleX != null && x in obstacleX && y in 16..31) 1000
                else minOf(floorDepth, 3500)
            coordinates[2 * index] = if (roll) center[0] + center[1] - y else x.toFloat()
            coordinates[2 * index + 1] = if (roll) center[1] + x - center[0] else y.toFloat()
        }
        val cameraPose = if (roll) floatArrayOf(
            0f, 1f, 0f, 0f, -1f, 0f, 0f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 1f,
        ) else pose
        return LiveDepthLane.observe(width, height, depths, IntArray(depths.size) { confidence },
            coordinates, focal, center, cameraPose, laneDirection = laneDirection)
    }

    @Test fun nearbySurfaceInsideLaneIsObservedAtItsForwardRange() {
        val result = scene(26..37)
        assertEquals(LaneState.OBSTACLE, result.state)
        assertEquals(1f, result.nearRangeM!!, 0.001f)
        assertEquals(0.9f, result.floorBelowCameraM!!, 0.01f)
        assertEquals(result, scene(26..37, roll = true))
    }

    @Test fun floorAndObjectOffToTheSideDoNotTriggerAnObstacle() {
        assertEquals(LaneState.NO_OBSERVATION, scene(null).state)
        assertEquals(LaneState.NO_OBSERVATION, scene(52..63).state)
    }

    @Test fun laneDirectionChangesWhichObstacleIsAheadWhileUsingTheSameFloor() {
        val cameraAhead = scene(26..37)
        assertEquals(cameraAhead, scene(26..37, laneDirection = floatArrayOf(0f, -2f)))
        val pathToTheRight = floatArrayOf(0.60f, -0.80f)
        val centerNowBesidePath = scene(26..37, laneDirection = pathToTheRight)
        assertEquals(LaneState.NO_OBSERVATION, centerNowBesidePath.state)
        assertEquals(cameraAhead.floorBelowCameraM, centerNowBesidePath.floorBelowCameraM)
        val sideNowAhead = scene(52..63, laneDirection = pathToTheRight)
        assertEquals(LaneState.OBSTACLE, sideNowAhead.state)
        assertEquals(scene(52..63).floorBelowCameraM, sideNowAhead.floorBelowCameraM)
        assertEquals("lane_direction_unresolved", scene(26..37, laneDirection = floatArrayOf(0f, 0f)).reason)
    }

    @Test fun untrustworthyDepthRemainsUnavailable() {
        assertEquals(LaneState.UNAVAILABLE, scene(26..37, confidence = 0).state)
    }

    private enum class BoxGaps { NONE, MISSING_DEPTH, MEASURED_FLOOR }

    private fun lowBox(
        centerX: Float?,
        confidence: Int = 255,
        gaps: BoxGaps = BoxGaps.NONE,
        tallerHalf: Boolean = false,
        collectLowWithOrdinary: Boolean = false,
        boxRange: Float = 1.4f,
        farM: Float = 2f,
        trace: LowFootprintTrace? = null,
        cameraZ: Float = 0f,
        secondRange: Float? = null,
    ): LaneObservation {
        val width = 128
        val height = 96
        val focal = floatArrayOf(85f, 85f)
        val center = floatArrayOf(64f, 48f)
        val angle = (20 * Math.PI / 180).toFloat()
        val c = cos(angle)
        val s = sin(angle)
        val pose = floatArrayOf(1f, 0f, 0f, 0f, 0f, c, -s, 0f, 0f, s, c, 0f, 0f, 0f, cameraZ, 1f)
        val depth = IntArray(width * height)
        val quality = IntArray(depth.size) { confidence }
        val coordinates = FloatArray(depth.size * 2)
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            val cameraY = (center[1] - y) / focal[1]
            val up = c * cameraY - s
            val floorDepth = if (up < 0f) -1.2f / up else Float.POSITIVE_INFINITY
            val faceDepth = boxRange / (c + s * cameraY)
            val faceX = ((x - center[0]) / focal[0]) * faceDepth
            val boxHeight = 1.2f + up * faceDepth
            val top = if (tallerHalf && centerX != null && faceX < centerX) 0.30f else 0.12f
            val hitsBox = centerX != null && faceX in (centerX - 0.17f)..(centerX + 0.17f) &&
                boxHeight in 0f..top
            val gap = hitsBox && x % 2 == 0 && y % 2 == 0
            if (gap && gaps == BoxGaps.MISSING_DEPTH) quality[i] = 0
            val hitsFace = hitsBox && !(gap && gaps == BoxGaps.MEASURED_FLOOR)
            var visible = if (hitsFace) faceDepth else floorDepth
            if (secondRange != null) {
                val other = secondRange / (c + s * cameraY)
                val otherX = ((x - center[0]) / focal[0]) * other
                if (otherX in 0.03f..0.37f && 1.2f + up * other in 0f..0.12f) {
                    visible = minOf(visible, other)
                }
            }
            depth[i] = (1000f * minOf(3.5f, visible)).toInt()
            coordinates[2 * i] = x.toFloat()
            coordinates[2 * i + 1] = y.toFloat()
        }
        return LiveDepthLane.observe(width, height, depth, quality,
            coordinates, focal, center, pose, collectLowWithOrdinary = collectLowWithOrdinary,
            farM = farM, trace = trace)
    }

    @Test fun movingPastTheNearFaceSelectsTheSecondBoxAndReturningRecoversTheFirstId() {
        val trace = LowFootprintTrace()
        val tracker = ObstacleTracker()
        // Two stationary faces at world Z -1.40 and -1.95. The first leaves the 0.75 m lane.
        fun sample(tick: Int, travel: Float, expectedZ: Float): TrackResult {
            lowBox(-.2f, boxRange = 1.40f - travel, secondRange = 1.95f - travel,
                cameraZ = -travel, trace = trace)
            val face = checkNotNull(trace.bounds)
            assertEquals(expectedZ, face.minZ, .01f)
            assertEquals(expectedZ, face.maxZ, .01f)
            return tracker.observe(1L + tick * 100_000_000L, face)
        }
        assertEquals(TrackResult(Association.PENDING), sample(0, 0f, -1.40f))
        assertEquals(TrackResult(Association.FIRST, 1), sample(1, .05f, -1.40f))
        assertEquals(TrackResult(Association.SAME, 1), sample(2, .20f, -1.40f))
        assertEquals(TrackResult(Association.PENDING), sample(3, .70f, -1.95f))
        assertEquals(TrackResult(Association.NEW, 2), sample(4, .75f, -1.95f))
        assertEquals(TrackResult(Association.PENDING), sample(5, .20f, -1.40f))
        assertEquals(TrackResult(Association.RETURN, 1), sample(6, .05f, -1.40f))
    }

    @Test fun traceFollowsOnlyTheCurrentMeasuredLowFaceWithoutChangingDetection() {
        val trace = LowFootprintTrace()
        val ordinary = lowBox(.08f)
        assertEquals(ordinary, lowBox(.08f, trace = trace))
        val face = checkNotNull(trace.bounds)
        assertEquals(-.09f, face.minX, .04f)
        assertEquals(.25f, face.maxX, .05f)
        assertEquals(-1.4f, face.minZ, .01f)
        assertEquals(-1.4f, face.maxZ, .01f)
        lowBox(.08f, confidence = 0, trace = trace)
        assertNull(trace.bounds)
        lowBox(.08f, boxRange = 2.2f, farM = 2.5f, trace = trace)
        assertEquals(-2.2f, checkNotNull(trace.bounds).maxZ, .01f)
        lowBox(null, trace = trace)
        assertNull(trace.bounds)
    }

    @Test fun extendedRangeRequiresOptInAndCannotSeeBeyondTheTrialBoundary() {
        assertNull(lowBox(0f, boxRange = 2.2f).lowObstacle)
        val longer = lowBox(0f, boxRange = 2.2f, farM = 2.5f)
        assertEquals(2.2f, checkNotNull(longer.lowObstacle).nearRangeM, .01f)
        assertNull(lowBox(0f, boxRange = 2.6f, farM = 2.5f).lowObstacle)
        assertNull(lowBox(.7f, boxRange = 2.2f, farM = 2.5f).lowObstacle)
    }

    @Test fun lowBoxProvidesEvidenceOnlyWithUsableDepthInsideTheLane() {
        val observation = lowBox(0f)
        assertEquals(LaneState.NO_OBSERVATION, observation.state)
        assertEquals(1.4f, checkNotNull(observation.lowObstacle).nearRangeM, 0.01f)
        assertNull(lowBox(null).lowObstacle)
        assertNull(lowBox(0.65f).lowObstacle)
        assertNull(lowBox(0f, confidence = 0).lowObstacle)
    }

    @Test fun lowBoxSurvivesMissingPixelsButMeasuredFloorCannotFillABoxPatch() {
        val partial = lowBox(0f, gaps = BoxGaps.MISSING_DEPTH)
        assertEquals(1.4f, checkNotNull(partial.lowObstacle).nearRangeM, 0.01f)
        assertNull(lowBox(0f, gaps = BoxGaps.MEASURED_FLOOR).lowObstacle)
        assertNull(lowBox(0.65f, gaps = BoxGaps.MISSING_DEPTH).lowObstacle)
    }

    @Test fun researchScanCanKeepLowSupportAlongsideAnOrdinaryObstacle() {
        val ordinary = lowBox(0f, tallerHalf = true)
        val withLowSupport = lowBox(0f, tallerHalf = true, collectLowWithOrdinary = true)

        assertEquals(LaneState.OBSTACLE, ordinary.state)
        assertNull(ordinary.lowObstacle)
        assertEquals(ordinary, withLowSupport.copy(lowObstacle = null))
        assertEquals(1.4f, checkNotNull(withLowSupport.lowObstacle).nearRangeM, 0.01f)
    }

    @Test fun cameraSupportMustStillBeInsideTheMovementLane() {
        val evidence = LowObstacleEvidence(0.08f, -1.3f, 1.2f, 10)
        val straight = floatArrayOf(0f, -2f)
        assertTrue(LiveDepthLane.containsLowSupport(evidence, 0f, 0f, straight))
        assertFalse(LiveDepthLane.containsLowSupport(evidence, 0.6f, 0f, straight))
        assertFalse(LiveDepthLane.containsLowSupport(evidence, 0f, 1f, straight))
        assertFalse(LiveDepthLane.containsLowSupport(evidence, 0f, 0f, floatArrayOf(0f, 0f)))
        assertFalse(LiveDepthLane.containsLowSupport(evidence, 0f, 0f, floatArrayOf(1f, 0f)))
    }

    @Test fun lowObstacleConfirmationRequiresFreshAgreementAndClearsOnLostDepth() {
        val confirmation = LowObstacleConfirmation()
        val box = checkNotNull(lowBox(0f).lowObstacle)
        assertFalse(confirmation.observe(1L, box))
        assertTrue(confirmation.observe(100_000_001L, box.copy(nearRangeM = 1.3f)))
        assertFalse(confirmation.observe(100_000_001L, box))
        assertFalse(confirmation.observe(200_000_001L, box))
        assertFalse(confirmation.observe(300_000_001L, box.copy(worldX = box.worldX + 0.3f)))
        assertFalse(confirmation.observe(400_000_001L, null))
        assertFalse(confirmation.observe(500_000_001L, box))
        assertFalse(confirmation.observe(800_000_001L, box))
        assertTrue(confirmation.observe(900_000_001L, box))
    }

    private fun floorAndWall(tracker: LiveFloorContinuity, timeNs: Long, wallRange: Float,
                             cameraRise: Float = 0f, confidence: Int = 255): LaneObservation {
        val width = 128
        val height = 96
        val focal = floatArrayOf(85f, 85f)
        val center = floatArrayOf(64f, 48f)
        val angle = (14 * Math.PI / 180).toFloat()
        val c = cos(angle)
        val s = sin(angle)
        val pose = floatArrayOf(1f, 0f, 0f, 0f, 0f, c, -s, 0f, 0f, s, c, 0f, 0f, cameraRise, 0f, 1f)
        val depth = IntArray(width * height)
        val coordinates = FloatArray(depth.size * 2)
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            val cameraY = (center[1] - y) / focal[1]
            val downward = s - c * cameraY
            val toFloor = if (downward > 0) (1.2f + cameraRise) / downward else Float.POSITIVE_INFINITY
            val toWall = wallRange / (c + s * cameraY)
            depth[i] = (1000f * minOf(toFloor, toWall)).toInt()
            coordinates[2 * i] = x.toFloat()
            coordinates[2 * i + 1] = y.toFloat()
        }
        return tracker.observe(timeNs, width, height, depth, IntArray(depth.size) { confidence },
            coordinates, focal, center, pose)
    }

    @Test fun currentFloorSupportCanKeepPositiveReturnsAfterTheDirectFitFails() {
        val tracker = LiveFloorContinuity()
        assertEquals(LaneState.UNAVAILABLE, floorAndWall(tracker, 1L, 1.6f).state)
        assertEquals(LaneState.NO_OBSERVATION, floorAndWall(tracker, 100_000_001L, 3.4f).state)
        assertEquals(LaneState.UNAVAILABLE, floorAndWall(tracker, 200_000_001L, 1.6f).state)
        floorAndWall(tracker, 300_000_001L, 3.4f)
        floorAndWall(tracker, 400_000_001L, 3.4f)
        val result = floorAndWall(tracker, 500_000_001L, 1.6f, cameraRise = 0.04f)
        assertTrue(result.floorFromReference)
        assertEquals(LaneState.OBSTACLE, result.state)
        assertEquals(1.24f, result.floorBelowCameraM!!, 0.01f)
        assertEquals(1.6f, result.nearRangeM!!, 0.01f)
        assertEquals(LaneState.UNAVAILABLE, floorAndWall(tracker, 600_000_001L, 1.6f, confidence = 0).state)
        assertEquals(LaneState.UNAVAILABLE, floorAndWall(tracker, 3_400_000_002L, 1.6f).state)
    }

    @Test fun sourceOrderAndLocalExpiryAreIndependent() {
        val order = LiveDepthOrder()
        assertEquals("waiting_for_camera", order.check(0))
        assertNull(order.check(9_000_000_000L))
        assertEquals("duplicate_camera_frame", order.check(9_000_000_000L))
        assertEquals("source_clock_reversed", order.check(8_000_000_000L))
        val reading = LiveDepthReading(scene(26..37), 9_000_000_000L, 1L, 5L)
        assertNull(reading.currentAt(4))
        assertNotNull(reading.currentAt(LiveDepthReading.RESULT_TTL_NS))
        assertNull(reading.currentAt(LiveDepthReading.RESULT_TTL_NS + 1))
        assertTrue(reading.processingNs == 4L)
    }
}
