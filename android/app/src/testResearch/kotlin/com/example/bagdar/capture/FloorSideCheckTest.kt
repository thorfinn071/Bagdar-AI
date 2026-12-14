package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

class FloorSideCheckTest {
    private enum class Scene { FLOOR, WALL, LOW, HIGH, DROP, MISSING, SPARSE, NO_HEAD, HOLE }

    /** Render native axial depth with a pitched camera, front face and independent side surfaces. */
    private fun render(
        left: Scene, right: Scene, centreHeight: Float = 0.85f, rolled: Boolean = false,
        trace: PatchTrace? = null,
    ): Pair<LaneObservation, FloorComparison> {
        val w = 160
        val h = 120
        val focal = floatArrayOf(98f, 98f)
        val centre = floatArrayOf(80f, 60f)
        val angle = Math.toRadians(16.0).toFloat()
        val c = cos(angle)
        val s = sin(angle)
        val pose = if (!rolled) floatArrayOf(
            1f, 0f, 0f, 0f, 0f, c, -s, 0f, 0f, s, c, 0f, 0f, 0f, 0f, 1f,
        ) else floatArrayOf(
            0f, c, -s, 0f, -1f, 0f, 0f, 0f, 0f, s, c, 0f, 0f, 0f, 0f, 1f,
        )
        val depth = IntArray(w * h)
        val confidence = IntArray(depth.size) { 255 }
        val pixels = FloatArray(depth.size * 2)
        for (i in depth.indices) {
            val u = i % w + 0.5f - centre[0]
            val v = centre[1] - (i / w + 0.5f)
            pixels[2 * i] = centre[0] + if (rolled) v else u
            pixels[2 * i + 1] = centre[1] - if (rolled) -u else v
            val up = c * v / focal[1] - s
            val forward = c + s * v / focal[1]
            val face = 1.65f / forward
            val x = abs(u / focal[0]) * face
            val y = 1.10f + up * face
            val side = if (u < 0) left else right
            val behind = if (up < 0) minOf(4f, -1.10f / up) else 4f
            val floorX = abs(u / focal[0]) * behind
            val floorZ = forward * behind
            var hit = when {
                x <= 0.18f && y in 0f..centreHeight -> face
                x in 0.46f..0.84f && (when (side) {
                    Scene.WALL -> y in 0f..1.5f
                    Scene.LOW -> y in 0f..0.09f
                    Scene.HIGH -> y in 1.51f..1.68f
                    else -> false
                }) -> face
                else -> behind
            }
            if (floorX in 0.56f..1.06f && floorZ in 1.42f..1.94f) {
                if (side == Scene.DROP) hit *= 1.15f
                if (side == Scene.HOLE) hit = 0f
            }
            if (side == Scene.MISSING || (side == Scene.NO_HEAD && y > 1.4f)) hit = 0f
            if (side == Scene.SPARSE) confidence[i] = 199
            depth[i] = (hit * 1000).toInt()
        }
        val lane = LiveDepthLane.observe(w, h, depth, confidence, pixels, focal, centre, pose)
        val comparison = FloorSideCheck.compare(lane.nearRangeM ?: lane.lowObstacle?.nearRangeM ?: 1.65f,
            lane.floorBelowCameraM ?: 1.10f, depth, confidence, pixels, focal, centre, pose, trace)
        return lane to comparison
    }

    @Test fun diagnosticsDistinguishMissingBandsFromVetoWithoutChangingComparison() {
        val trace = PatchTrace()
        val reference = render(Scene.FLOOR, Scene.NO_HEAD)
        assertEquals(reference, render(Scene.FLOOR, Scene.NO_HEAD, trace = trace))
        assertEquals("compared", trace.result)
        assertEquals(PatchCounts(0, 16, 4095), trace.left)
        assertEquals(0, trace.right!!.rayMask and 0xf00)
        render(Scene.DROP, Scene.WALL, trace = trace)
        assertEquals("possible_drop", trace.result)
        assertNull(trace.left)
        assertNull(trace.right)
    }

    @Test fun mirroredScenesChooseOppositeChecksAndKeepTheCentreWarning() {
        for (rolled in listOf(false, true)) {
            val (lane, choice) = render(Scene.FLOOR, Scene.WALL, rolled = rolled)
            assertEquals(LaneState.OBSTACLE, lane.state)
            assertEquals(FloorComparison(PatchState.FLOOR, PatchState.OBSTRUCTION), choice)
            assertEquals(InspectionSide.LEFT, choice.side)
            assertEquals(InspectionSide.RIGHT, render(Scene.WALL, Scene.FLOOR, rolled = rolled).second.side)
        }
    }

    @Test fun depthFramesProduceTheWarningAndThenTheMatchingCheck() {
        for ((a, b, expected) in listOf(
            Triple(Scene.FLOOR, Scene.WALL, InspectionCue.CHECK_LEFT),
            Triple(Scene.WALL, Scene.FLOOR, InspectionCue.CHECK_RIGHT),
            Triple(Scene.WALL, Scene.HIGH, InspectionCue.UNKNOWN),
            Triple(Scene.FLOOR, Scene.FLOOR, InspectionCue.UNKNOWN),
            Triple(Scene.WALL, Scene.HOLE, InspectionCue.UNKNOWN),
        )) {
            val voice = SideCheckSequence()
            val tracker = SideInspectionTracker()
            val pose = FloatArray(16) { if (it % 5 == 0) 1f else 0f }
            for (frame in 0..10) {
                val (lane, patches) = render(a, b)
                val time = frame * 100_000_000L + 1
                val comparison = tracker.observe(time, time, lane, false, pose, patches)
                val reading = LiveDepthReading(lane, time, time, time, comparison)
                if (frame == 10) voice.finished()
                assertEquals("$a/$b frame $frame", if (frame == 10) expected else InspectionCue.WARNING,
                    voice.update(reading, time))
            }
        }
    }

    @Test fun emptyOrSideOnlySceneHasNoAheadWarning() {
        for (side in listOf(Scene.FLOOR, Scene.WALL)) {
            val lane = render(Scene.FLOOR, side, centreHeight = -1f).first
            assertEquals(LaneState.NO_OBSERVATION, lane.state)
            assertNull(lane.lowObstacle)
        }
    }

    @Test fun floorAloneIsInsufficientIfBodyOrHeadIsBlocked() {
        for (hazard in listOf(Scene.LOW, Scene.HIGH, Scene.WALL, Scene.NO_HEAD, Scene.DROP)) {
            val probe = render(hazard, Scene.WALL)
            assertNull(hazard.name, probe.second.side)
        }
    }

    @Test fun absentOrWeakReturnsAreNeverAnAlternativeOrAReasonToPickTheOppositeSide() {
        for (invalid in listOf(Scene.HOLE, Scene.MISSING, Scene.SPARSE)) {
            assertNull(invalid.name, render(invalid, Scene.WALL).second.side)
            assertNull(invalid.name, render(invalid, Scene.FLOOR).second.side)
        }
        assertNull(render(Scene.FLOOR, Scene.FLOOR).second.side)
    }

    @Test fun lowObstacleCanBeCheckedAfterConfirmation() {
        val (lane, check) = render(Scene.FLOOR, Scene.WALL, centreHeight = 0.12f)
        assertEquals(LaneState.NO_OBSERVATION, lane.state)
        assertEquals(1.65f, checkNotNull(lane.lowObstacle).nearRangeM, 0.01f)
        assertEquals(InspectionSide.LEFT, check.side)
    }
}
