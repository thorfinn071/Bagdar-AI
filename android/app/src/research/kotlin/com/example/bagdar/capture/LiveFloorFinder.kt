package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.sqrt

/**
 * Research replay experiment. Furniture can hide the floor or look like it, so this keeps a short
 * memory of where the floor was and looks for the lowest level surface in the current reading.
 *
 * Only [LiveDepthLane]'s own estimate can start a memory. It has to repeat, and to be as far down as a
 * floor is from a phone in the hand: a bed can fill the view from close above. A surface well above a
 * remembered floor is furniture, unless the camera went up with it. A remembered floor that is not
 * visible now supports positive returns only: it never says that nothing was found.
 */
internal class LiveFloorFinder {
    private data class Sighting(val timestampNs: Long, val floorY: Float, val cameraX: Float,
                                val cameraY: Float, val cameraZ: Float)

    private var lastSourceNs = 0L
    private var previous: Sighting? = null
    private var remembered: Sighting? = null

    /** [direct] is the floor that [LiveDepthLane] found in this same reading, or null. */
    fun choose(
        sourceNs: Long, width: Int, height: Int, depthMm: IntArray, confidence: IntArray,
        imageCoordinates: FloatArray, focalLength: FloatArray, principalPoint: FloatArray,
        cameraToWorld: FloatArray, direct: Float?,
    ): FloorEstimate? {
        val size = width * height
        require(depthMm.size == size && confidence.size == size && imageCoordinates.size == size * 2)
        require(focalLength.size == 2 && principalPoint.size == 2 && cameraToWorld.size == 16)
        if (sourceNs <= lastSourceNs || cameraToWorld.any { !it.isFinite() }) {
            previous = null
            remembered = null
            return null
        }
        lastSourceNs = sourceNs
        val cameraX = cameraToWorld[12]
        val cameraY = cameraToWorld[13]
        val cameraZ = cameraToWorld[14]
        val memory = remembered?.takeIf {
            sourceNs - it.timestampNs <= MAX_AGE_NS && hypot(cameraX - it.cameraX, cameraZ - it.cameraZ) <= MAX_TRAVEL_M
        }
        remembered = memory

        val lowest = lowestLevelSurface(width, height, depthMm, confidence, imageCoordinates,
            focalLength, principalPoint, cameraToWorld)
        var seen = direct
        if (lowest != null && if (direct == null) memory != null else lowest - direct > NEW_LEVEL_M) seen = lowest
        if (seen != null && memory != null) {
            val rise = cameraY - seen - memory.floorY
            if (rise > NEW_LEVEL_M && cameraY - memory.cameraY < CLIMB_SHARE * rise) seen = null
        }
        if (seen == null) {
            previous = null
            return memory?.let { cameraY - it.floorY }?.takeIf { it in MIN_HEIGHT_M..MAX_HEIGHT_M }
                ?.let { FloorEstimate(it, seenNow = false) }
        }
        val sighting = Sighting(sourceNs, cameraY - seen, cameraX, cameraY, cameraZ)
        val before = previous
        if (before != null && sourceNs - before.timestampNs <= PAIR_MAX_GAP_NS &&
            abs(sighting.floorY - before.floorY) <= SAME_LEVEL_M && (memory != null || seen >= MIN_START_M)
        ) {
            remembered = sighting
        } else if (memory != null && abs(sighting.floorY - memory.floorY) > SAME_LEVEL_M) {
            remembered = null
        }
        previous = sighting
        return FloorEstimate(seen, seenNow = true)
    }

    /** Distance below the camera of the lowest height that holds enough level surface, or null. */
    private fun lowestLevelSurface(
        width: Int, height: Int, depthMm: IntArray, confidence: IntArray, imageCoordinates: FloatArray,
        focalLength: FloatArray, principalPoint: FloatArray, pose: FloatArray,
    ): Float? {
        val heading = hypot(pose[8], pose[10])
        if (heading < 0.1f) return null
        val aheadX = -pose[8] / heading
        val aheadZ = -pose[10] / heading
        val size = width * height
        val side = FloatArray(size)
        val up = FloatArray(size)
        val ahead = FloatArray(size)
        val searched = BooleanArray(size)
        val valid = BooleanArray(size)
        for (i in 0 until size) {
            val cx = (imageCoordinates[2 * i] - principalPoint[0]) / focalLength[0]
            val cy = (principalPoint[1] - imageCoordinates[2 * i + 1]) / focalLength[1]
            val depth = depthMm[i] / 1000f
            val x = (pose[0] * cx + pose[4] * cy - pose[8]) * depth
            val y = (pose[1] * cx + pose[5] * cy - pose[9]) * depth
            val z = (pose[2] * cx + pose[6] * cy - pose[10]) * depth
            if (!x.isFinite() || !y.isFinite() || !z.isFinite()) return null
            side[i] = -aheadZ * x + aheadX * z
            up[i] = y
            ahead[i] = aheadX * x + aheadZ * z
            valid[i] = depthMm[i] > 0 && confidence[i] >= 200
            searched[i] = valid[i] && ahead[i] in 0.45f..3.5f && abs(side[i]) < 1.5f && y < -0.10f * ahead[i]
        }

        val counts = IntArray(BINS)
        val level = FloatArray(size)
        var levelCount = 0
        for (y in 0 until height - STEP) for (x in 0 until width - STEP) {
            val i = y * width + x
            val right = i + STEP
            val below = i + STEP * width
            if (!searched[i] || !valid[right] || !valid[below]) continue
            val ax = side[right] - side[i]
            val ay = up[right] - up[i]
            val az = ahead[right] - ahead[i]
            val bx = side[below] - side[i]
            val by = up[below] - up[i]
            val bz = ahead[below] - ahead[i]
            if (ax * ax + ay * ay + az * az >= 0.25f * 0.25f || bx * bx + by * by + bz * bz >= 0.35f * 0.35f) continue
            val nx = ay * bz - az * by
            val ny = az * bx - ax * bz
            val nz = ax * by - ay * bx
            val length = sqrt(nx * nx + ny * ny + nz * nz)
            if (!(length > 0f) || abs(ny) < LEVEL_COS * length) continue
            level[levelCount++] = -up[i]
            val bin = floor((-up[i] - FIRST_BIN_M) * 100).toInt()
            if (bin in 0 until BINS) counts[bin]++
        }

        // Search upwards from the lowest height, then climb to that surface's own peak.
        fun held(bin: Int) = (bin - BAND + 1..bin).sumOf { if (it >= 0) counts[it] else 0 }
        fun centre(bin: Int) = FIRST_BIN_M + (bin - BAND / 2 + 0.5f) / 100
        val first = (BINS - 1 downTo 0).firstOrNull {
            centre(it) in MIN_HEIGHT_M..MAX_HEIGHT_M && held(it) >= MIN_LEVEL_PIXELS
        } ?: return null
        val peak = (maxOf(0, first - BAND)..first).maxByOrNull { held(it) } ?: return null
        val near = level.copyOf(levelCount).filter { abs(it - centre(peak)) <= 0.035f }.sorted()
        return near[near.size / 2].takeIf { it in MIN_HEIGHT_M..MAX_HEIGHT_M }
    }

    private companion object {
        const val PAIR_MAX_GAP_NS = 250_000_000L
        const val MAX_AGE_NS = 5_000_000_000L
        const val MAX_TRAVEL_M = 1.5f
        const val SAME_LEVEL_M = 0.06f
        const val NEW_LEVEL_M = 0.10f
        const val CLIMB_SHARE = 0.6f
        const val MIN_START_M = 0.8f
        const val MIN_HEIGHT_M = 0.4f
        const val MAX_HEIGHT_M = 1.8f
        const val FIRST_BIN_M = 0.30f
        const val BINS = 170
        const val BAND = 7
        const val STEP = 3
        const val MIN_LEVEL_PIXELS = 120
        val LEVEL_COS = cos(Math.toRadians(20.0)).toFloat()
    }
}
