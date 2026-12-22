package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.cos
import kotlin.math.sin

/** A tilted phone 1.2 m above the floor. A bed is a level surface 0.5 m high that starts at some distance. */
class LiveFloorFinderTest {
    private val width = 128
    private val height = 96
    private val focal = floatArrayOf(85f, 85f)
    private val center = floatArrayOf(64f, 48f)
    private val finder = LiveFloorFinder()
    private var timeNs = 1L

    private fun view(bedFrom: Float? = null, wall: Float = 3.4f, rise: Float = 0f, moved: Float = 0f,
                     floorRise: Float = 0f, afterNs: Long = 100_000_000L, confidence: Int = 255,
                     box: Boolean = false): Pair<LaneObservation, LaneObservation> {
        timeNs += afterNs
        val angle = (25 * Math.PI / 180).toFloat()
        val c = cos(angle)
        val s = sin(angle)
        val pose = floatArrayOf(1f, 0f, 0f, 0f, 0f, c, -s, 0f, 0f, s, c, 0f, moved, rise, 0f, 1f)
        val depth = IntArray(width * height)
        val uv = FloatArray(depth.size * 2)
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            val cameraY = (center[1] - y) / focal[1]
            val cameraX = (x - center[0]) / focal[0]
            val down = s - c * cameraY
            val ahead = c + s * cameraY
            val camera = 1.2f + rise
            var hit = wall / ahead
            if (down > 0) hit = minOf(hit, (camera - floorRise) / down)
            if (bedFrom != null) {
                val top = if (down > 0) (camera - 0.5f) / down else Float.POSITIVE_INFINITY
                if (top * ahead >= bedFrom) hit = minOf(hit, top)
                val front = bedFrom / ahead
                if (camera - front * down in 0f..0.5f) hit = minOf(hit, front)
            }
            if (box) {
                val top = if (down > 0) (camera - 0.10f) / down else Float.POSITIVE_INFINITY
                if (top * ahead in 1.2f..1.5f && kotlin.math.abs(top * cameraX) < 0.2f) hit = minOf(hit, top)
            }
            depth[i] = (1000f * hit).toInt()
            uv[2 * i] = x.toFloat()
            uv[2 * i + 1] = y.toFloat()
        }
        val levels = IntArray(depth.size) { confidence }
        val now = LiveDepthLane.observe(width, height, depth, levels, uv, focal, center, pose)
        val choice = finder.choose(timeNs, width, height, depth, levels, uv, focal, center, pose, now.floorBelowCameraM)
        val fixed = if (choice == null) LiveDepthLane.unavailable("floor_unresolved") else
            LiveDepthLane.observe(width, height, depth, levels, uv, focal, center, pose, chosenFloor = choice)
        return now to fixed
    }

    private fun floorTwice() = repeat(2) { view() }

    @Test fun aVisibleFloorGivesTheSameAnswerAsBefore() {
        repeat(3) {
            val (now, fixed) = view()
            assertEquals(LaneState.NO_OBSERVATION, now.state)
            assertEquals(now, fixed)
        }
        val (now, fixed) = view(box = true)
        assertNotNull(now.lowObstacle)
        assertEquals(now, fixed)
    }

    @Test fun aBedIsAnObstacleOnceTheFloorWasSeen() {
        floorTwice()
        val (now, fixed) = view(bedFrom = 0.3f)
        // The current rule takes the bed for the floor and finds nothing in the way.
        assertEquals(0.7f, now.floorBelowCameraM!!, 0.02f)
        assertEquals(LaneState.NO_OBSERVATION, now.state)
        assertEquals(1.2f, fixed.floorBelowCameraM!!, 0.02f)
        assertEquals(LaneState.OBSTACLE, fixed.state)
        assertTrue(fixed.floorFromReference)
    }

    @Test fun aNarrowStripOfFloorCountsOnlyAfterTheFloorWasSeen() {
        val (now, fixed) = view(bedFrom = 1.0f)
        assertEquals(now.floorBelowCameraM, fixed.floorBelowCameraM)
        floorTwice()
        val (_, later) = view(bedFrom = 1.0f)
        assertEquals(1.2f, later.floorBelowCameraM!!, 0.02f)
        assertFalse(later.floorFromReference)
        assertEquals(LaneState.OBSTACLE, later.state)
    }

    @Test fun aRememberedFloorNeverSaysThatNothingWasFound() {
        floorTwice()
        // A wall beyond the lane hides the floor.
        val fixed = view(wall = 2.3f, confidence = 0).second
        assertEquals(LaneState.UNAVAILABLE, fixed.state)
        assertEquals("reference_without_obstacle", fixed.reason)
        assertNull(fixed.lowObstacle)
    }

    @Test fun oneSightingIsNotRemembered() {
        view()
        assertEquals("floor_unresolved", view(confidence = 0).second.reason)
    }

    @Test fun aSurfaceCloseBelowThePhoneCannotStartAMemory() {
        // The bed is 0.7 m below the phone. It is still used while it is seen, as before.
        repeat(3) { assertEquals(0.7f, view(bedFrom = 0.3f).second.floorBelowCameraM!!, 0.02f) }
        assertEquals("floor_unresolved", view(confidence = 0).second.reason)
        // A known floor stays known when the phone is lowered.
        floorTwice()
        repeat(3) { assertEquals(0.75f, view(rise = -0.45f).second.floorBelowCameraM!!, 0.02f) }
        assertTrue(view(rise = -0.45f, confidence = 0).second.floorFromReference)
    }

    @Test fun memoryEndsWithTimeDistanceAndAReversedClock() {
        floorTwice()
        assertTrue(view(bedFrom = 0.3f, afterNs = 4_900_000_000L).second.floorFromReference)
        assertFalse(view(bedFrom = 0.3f, afterNs = 200_000_000L).second.floorFromReference)
        floorTwice()
        assertTrue(view(bedFrom = 0.3f, moved = 1.4f).second.floorFromReference)
        assertFalse(view(bedFrom = 0.3f, moved = 1.6f).second.floorFromReference)
        floorTwice()
        assertEquals("floor_unresolved", view(afterNs = -1L).second.reason)
        assertFalse(view(bedFrom = 0.3f).second.floorFromReference)
    }

    @Test fun climbingAStepMovesTheFloorButABedDoesNot() {
        floorTwice()
        val (_, climbed) = view(rise = 0.17f, floorRise = 0.17f)
        assertEquals(1.2f, climbed.floorBelowCameraM!!, 0.02f)
        assertEquals(LaneState.NO_OBSERVATION, climbed.state)
        // The new level restarts the memory.
        floorTwice()
        assertTrue(view(bedFrom = 0.3f, rise = 0.17f).second.floorFromReference)
    }
}
