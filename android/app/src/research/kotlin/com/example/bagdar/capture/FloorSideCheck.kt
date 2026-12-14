package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.hypot

internal enum class InspectionSide { LEFT, RIGHT }
internal enum class PatchState { FLOOR, OBSTRUCTION, UNKNOWN }

/** Optional replay trace. A veto leaves both patch counts unset. */
internal class PatchTrace {
    var result = "not_evaluated"
    var left: PatchCounts? = null
    var right: PatchCounts? = null
}

internal data class PatchCounts(val obstacles: Int, val floorCells: Int, val rayMask: Int)

internal data class FloorComparison(val left: PatchState, val right: PatchState) {
    // Never choose the other side just because one side is missing.
    val side: InspectionSide? get() = when {
        left == PatchState.FLOOR && right == PatchState.OBSTRUCTION -> InspectionSide.LEFT
        right == PatchState.FLOOR && left == PatchState.OBSTRUCTION -> InspectionSide.RIGHT
        else -> null
    }
}

/**
 * Stationary Research only. Sample two floor patches next to the measured
 * obstacle. These are observations in camera coordinates, not a route from
 * the user's feet. In particular, the space behind the obstacle is unknown.
 */
internal object FloorSideCheck {
    private val unknown = FloorComparison(PatchState.UNKNOWN, PatchState.UNKNOWN)
    private const val INNER_M = 0.32f
    private const val CELL_M = 0.20f
    private const val GRID = 4
    private const val OUTER_M = INNER_M + GRID * CELL_M

    @JvmOverloads
    fun compare(
        rangeM: Float, floorM: Float, depthMm: IntArray, confidence: IntArray,
        imagePixels: FloatArray, focal: FloatArray, centre: FloatArray, pose: FloatArray,
        trace: PatchTrace? = null,
    ): FloorComparison {
        fun veto(reason: String): FloorComparison {
            trace?.result = reason
            trace?.left = null
            trace?.right = null
            return unknown
        }
        if (rangeM !in 1.15f..2f) return veto("outside_range")
        if (floorM !in 0.4f..1.8f ||
            depthMm.size != confidence.size || imagePixels.size != depthMm.size * 2 ||
            focal.size != 2 || centre.size != 2 || pose.size != 16 ||
            focal.any { !it.isFinite() || it <= 0 } || centre.any { !it.isFinite() } ||
            pose.any { !it.isFinite() }
        ) return veto("invalid_projection")
        val heading = hypot(pose[8], pose[10])
        if (heading !in 0.7f..1.001f) return veto("tilt")
        val fx = -pose[8] / heading
        val fz = -pose[10] / heading
        val left = Patch()
        val right = Patch()
        val near = rangeM - 0.4f
        val far = rangeM + 0.4f
        for (i in depthMm.indices) {
            if (depthMm[i] !in 1..65535 || confidence[i] !in 200..255) continue
            val u = (imagePixels[2 * i] - centre[0]) / focal[0]
            val v = (centre[1] - imagePixels[2 * i + 1]) / focal[1]
            if (!u.isFinite() || !v.isFinite()) return veto("invalid_projection")
            // Same optical depth and column-major pose as LiveDepthLane.
            val d = depthMm[i] * 0.001f
            val wx = (pose[0] * u + pose[4] * v - pose[8]) * d
            val wy = (pose[1] * u + pose[5] * v - pose[9]) * d
            val wz = (pose[2] * u + pose[6] * v - pose[10]) * d
            val z = fx * wx + fz * wz
            if (z < 0.25f) continue
            val x = -fz * wx + fx * wz
            val lateral = abs(x)
            val height = floorM + wy
            val patch = if (x < 0) left else right
            if (z > far) {
                // Count actual rays reaching beyond the far face at three heights.
                // A missing or occluded band cannot support a comparison.
                val scale = far / z
                patch.through(lateral * scale, floorM + wy * scale)
                continue
            }
            if (lateral >= OUTER_M) continue
            if (height < -0.05f) return veto("possible_drop")
            if (lateral < INNER_M) {
                if (z < near && height in 0.05f..1.95f) return veto("nearer_obstruction")
                continue
            }
            if (height in 0.05f..1.95f) patch.obstacles++
            if (z >= near && abs(height) <= 0.035f) patch.floor(lateral, z - near)
        }
        if (trace != null) {
            trace.result = "compared"
            trace.left = left.counts()
            trace.right = right.counts()
        }
        return FloorComparison(left.state(), right.state())
    }

    private class Patch {
        val floorHits = IntArray(GRID * GRID)
        var obstacles = 0
        var rayMask = 0

        fun floor(x: Float, distance: Float) {
            val col = ((x - INNER_M) / CELL_M).toInt()
            val row = (distance / CELL_M).toInt()
            if (col in 0 until GRID && row in 0 until GRID) floorHits[row * GRID + col]++
        }

        fun through(x: Float, height: Float) {
            if (x !in INNER_M..OUTER_M) return
            val col = ((x - INNER_M) / CELL_M).toInt()
            if (col >= GRID) return
            val row = when (height) {
                in 0.45f..0.65f -> 0
                in 1.00f..1.20f -> 1
                in 1.55f..1.75f -> 2
                else -> return
            }
            rayMask = rayMask or (1 shl (row * GRID + col))
        }

        fun counts() = PatchCounts(obstacles, floorHits.count { it >= 2 }, rayMask)

        fun state() = when {
            obstacles >= 8 -> PatchState.OBSTRUCTION
            obstacles > 0 || floorHits.any { it < 2 } || rayMask != (1 shl (3 * GRID)) - 1 -> PatchState.UNKNOWN
            else -> PatchState.FLOOR
        }
    }
}
