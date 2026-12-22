package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

internal enum class LaneState { OBSTACLE, NO_OBSERVATION, UNAVAILABLE }

internal data class LaneObservation(
    val state: LaneState,
    val reason: String,
    val floorBelowCameraM: Float? = null,
    val validFraction: Float? = null,
    val supportedCells: Int = 0,
    val nearRangeM: Float? = null,
    val floorFromReference: Boolean = false,
    val lowObstacle: LowObstacleEvidence? = null,
)

/** Floor height chosen outside the lane. A height that is not [seenNow] can only support positive returns. */
internal data class FloorEstimate(val belowCameraM: Float, val seenNow: Boolean)

/** Development geometry. Positive returns describe visible surfaces in a fixed test lane. */
internal object LiveDepthLane {
    private const val HALF_WIDTH = 0.40f
    private const val NEAR = 0.75f
    private const val FAR = 2.00f
    private const val LOW = 0.15f
    private const val HIGH = 1.30f
    private const val MIN_LOW_HEIGHT_M = 0.05f
    private const val MAX_PATCH_DEPTH_CHANGE_M = 0.10f
    private const val MIN_SUPPORTED_CELLS = 8
    private const val MIN_DEPTH_COVERAGE = 0.50f

    fun unavailable(reason: String) = LaneObservation(LaneState.UNAVAILABLE, reason)

    fun containsLowSupport(
        evidence: LowObstacleEvidence,
        cameraX: Float,
        cameraZ: Float,
        laneDirection: FloatArray,
    ): Boolean {
        val length = hypot(laneDirection[0], laneDirection[1])
        if (!length.isFinite() || length < 0.001f) return false
        val forwardX = laneDirection[0] / length
        val forwardZ = laneDirection[1] / length
        val x = evidence.worldX - cameraX
        val z = evidence.worldZ - cameraZ
        return x * forwardX + z * forwardZ in NEAR..FAR &&
            abs(-x * forwardZ + z * forwardX) <= HALF_WIDTH
    }

    @JvmOverloads
    fun observe(
        width: Int, height: Int, depthMm: IntArray, confidence: IntArray,
        imageCoordinates: FloatArray, focalLength: FloatArray, principalPoint: FloatArray,
        cameraToWorld: FloatArray,
        floorReferenceM: Float? = null,
        laneDirection: FloatArray? = null,
        collectLowWithOrdinary: Boolean = false,
        // Only the offline approach-speed comparison requests a longer lane.
        farM: Float = FAR,
        trace: LowFootprintTrace? = null,
        // Replay of LiveFloorFinder only. Null keeps the estimate below.
        chosenFloor: FloorEstimate? = null,
    ): LaneObservation {
        trace?.clear()
        require(farM in FAR..2.50f)
        val size = width * height
        require(width in 2..161 && height in 2..121 && depthMm.size == size && confidence.size == size)
        require(imageCoordinates.size == size * 2 && focalLength.size == 2 && principalPoint.size == 2)
        require(cameraToWorld.size == 16)
        if (focalLength.any { !it.isFinite() || it <= 0 } || principalPoint.any { !it.isFinite() } ||
            cameraToWorld.any { !it.isFinite() }
        ) return unavailable("invalid_projection")

        // ARCore pose is column-major. Native image +y points down and optical depth points along -z.
        val headingLength = hypot(cameraToWorld[8], cameraToWorld[10])
        if (headingLength < 0.1f) return unavailable("forward_axis_unresolved")
        val cameraForwardX = -cameraToWorld[8] / headingLength
        val cameraForwardZ = -cameraToWorld[10] / headingLength
        val forwardX: Float
        val forwardZ: Float
        if (laneDirection == null) {
            forwardX = cameraForwardX
            forwardZ = cameraForwardZ
        } else {
            require(laneDirection.size == 2)
            val length = hypot(laneDirection[0], laneDirection[1])
            if (!length.isFinite() || length < 0.001f) return unavailable("lane_direction_unresolved")
            forwardX = laneDirection[0] / length
            forwardZ = laneDirection[1] / length
        }
        val lateral = FloatArray(size)
        val vertical = FloatArray(size)
        val forward = FloatArray(size)
        val valid = BooleanArray(size)
        val floorCandidates = FloatArray(size)
        val nearReference = if (floorReferenceM != null && floorReferenceM in 0.4f..1.8f)
            BooleanArray(size) else null
        var floorCount = 0
        for (i in 0 until size) {
            val px = imageCoordinates[2 * i]
            val py = imageCoordinates[2 * i + 1]
            if (!px.isFinite() || !py.isFinite()) return unavailable("invalid_projection")
            val cx = (px - principalPoint[0]) / focalLength[0]
            val cy = (principalPoint[1] - py) / focalLength[1]
            val wx = cameraToWorld[0] * cx + cameraToWorld[4] * cy - cameraToWorld[8]
            val wy = cameraToWorld[1] * cx + cameraToWorld[5] * cy - cameraToWorld[9]
            val wz = cameraToWorld[2] * cx + cameraToWorld[6] * cy - cameraToWorld[10]
            lateral[i] = -cameraForwardZ * wx + cameraForwardX * wz
            vertical[i] = wy
            forward[i] = cameraForwardX * wx + cameraForwardZ * wz
            valid[i] = depthMm[i] > 0 && confidence[i] >= 200
            if (!valid[i]) continue
            val depthM = depthMm[i] / 1000f
            val distance = depthM * forward[i]
            if (distance in 0.45f..3.5f && abs(lateral[i] * depthM) < 0.75f && wy < -0.23f * forward[i]) {
                val elevation = wy * depthM
                floorCandidates[floorCount++] = elevation
                if (nearReference != null && floorReferenceM != null) {
                    nearReference[i] = abs(elevation + floorReferenceM) <= 0.035f
                }
            }
        }
        val directFloor = if (chosenFloor == null) estimateFloor(floorCandidates, floorCount)
            else chosenFloor.belowCameraM.takeIf { chosenFloor.seenNow }
        val floor = directFloor ?: chosenFloor?.belowCameraM ?: floorReferenceM?.takeIf {
            nearReference != null && confirmsReference(width, height, nearReference, depthMm, lateral, vertical, forward)
        } ?: return unavailable("floor_unresolved")
        val usedReference = directFloor == null

        // Keep the floor estimate tied to the visible floor. Only rotate the volume
        // used to count obstacle returns when a replay supplies another heading.
        if (laneDirection != null) {
            val cos = cameraForwardX * forwardX + cameraForwardZ * forwardZ
            val sin = -cameraForwardZ * forwardX + cameraForwardX * forwardZ
            for (i in forward.indices) {
                val oldForward = forward[i]
                forward[i] = cos * oldForward + sin * lateral[i]
                lateral[i] = cos * lateral[i] - sin * oldForward
            }
        }

        var rayCount = 0
        var validCount = 0
        val hit = BooleanArray(size)
        for (i in 0 until size) {
            if (!intersects(lateral[i], vertical[i], forward[i], floor, farM)) continue
            rayCount++
            if (!valid[i]) continue
            validCount++
            val depthM = depthMm[i] / 1000f
            hit[i] = abs(lateral[i] * depthM) <= HALF_WIDTH &&
                forward[i] * depthM in NEAR..farM && vertical[i] * depthM + floor in LOW..HIGH
        }

        val ranges = FloatArray(size)
        var cells = 0
        for (y in 0 until height - 1) for (x in 0 until width - 1) {
            val i = y * width + x
            if (hit[i] && hit[i + 1] && hit[i + width] && hit[i + width + 1]) {
                ranges[cells++] = forward[i] * depthMm[i] / 1000f
            }
        }
        val coverage = if (rayCount > 0) validCount.toFloat() / rayCount else 0f
        val ordinaryObstacle = cells >= MIN_SUPPORTED_CELLS
        val lowObstacle = if (!usedReference && coverage >= MIN_DEPTH_COVERAGE &&
            (!ordinaryObstacle || collectLowWithOrdinary)
        ) {
            findLowObstacle(width, height, depthMm, valid, lateral, vertical, forward, floor,
                forwardX, forwardZ, cameraToWorld, farM, trace)
        } else null
        if (ordinaryObstacle) {
            ranges.sort(0, cells)
            return LaneObservation(LaneState.OBSTACLE, "positive_depth_returns", floor, coverage, cells,
                ranges[((cells - 1) * 0.10f).toInt()], usedReference, lowObstacle)
        }
        if (usedReference) return LaneObservation(LaneState.UNAVAILABLE, "reference_without_obstacle", floor,
            coverage, cells, floorFromReference = true)
        val state = if (coverage < MIN_DEPTH_COVERAGE) LaneState.UNAVAILABLE else LaneState.NO_OBSERVATION
        val reason = if (state == LaneState.UNAVAILABLE) "sparse_depth" else "no_supported_return"
        return LaneObservation(state, reason, floor, coverage, cells, lowObstacle = lowObstacle)
    }

    /**
     * Low returns sit close to the estimated floor. Three measured corners can support
     * a cell when the fourth corner lacks usable depth. A measured fourth corner still
     * has to belong to the same surface.
     */
    private fun findLowObstacle(
        width: Int, height: Int, depthMm: IntArray, valid: BooleanArray,
        lateral: FloatArray, vertical: FloatArray, forward: FloatArray, floor: Float,
        forwardX: Float, forwardZ: Float, cameraToWorld: FloatArray, farM: Float,
        trace: LowFootprintTrace?,
    ): LowObstacleEvidence? {
        val ranges = FloatArray(depthMm.size)
        for (index in ranges.indices) {
            if (!valid[index]) continue
            val depthM = depthMm[index] / 1000f
            val range = forward[index] * depthM
            if (range in NEAR..farM && abs(lateral[index] * depthM) <= HALF_WIDTH &&
                vertical[index] * depthM + floor in MIN_LOW_HEIGHT_M..LOW
            ) ranges[index] = range
        }

        val anchors = IntArray(ranges.size) { -1 }
        val cornerOffsets = intArrayOf(0, 1, width, width + 1)
        var totalCells = 0
        for (y in 0 until height - 1) for (x in 0 until width - 1) {
            val index = y * width + x
            var anchor = -1
            var nearest = Float.POSITIVE_INFINITY
            var farthest = 0f
            var missing = false
            for (offset in cornerOffsets) {
                val point = index + offset
                val range = ranges[point]
                if (range > 0f) {
                    if (anchor < 0) anchor = point
                    nearest = min(nearest, range)
                    farthest = max(farthest, range)
                } else if (!valid[point] && !missing) {
                    missing = true
                } else {
                    // Other measured surfaces and larger gaps cannot support this cell.
                    anchor = -1
                    break
                }
            }
            if (anchor >= 0 && farthest - nearest <= MAX_PATCH_DEPTH_CHANGE_M) {
                anchors[index] = anchor
                totalCells++
            }
        }
        if (totalCells < MIN_SUPPORTED_CELLS) return null

        val pending = IntArray(totalCells)
        val visited = BooleanArray(anchors.size)
        var closest: LowObstacleEvidence? = null
        for (first in anchors.indices) {
            if (anchors[first] < 0 || visited[first]) continue
            pending[0] = first
            visited[first] = true
            var count = 1
            var scanned = 0
            var nearRange = Float.POSITIVE_INFINITY
            var lateralSum = 0f
            var forwardSum = 0f
            while (scanned < count) {
                val index = pending[scanned++]
                val point = anchors[index]
                val range = ranges[point]
                nearRange = min(nearRange, range)
                forwardSum += range
                lateralSum += lateral[point] * (depthMm[point] / 1000f)
                fun addNeighbor(neighbor: Int) {
                    val anchor = anchors[neighbor]
                    if (anchor >= 0 && !visited[neighbor] &&
                        abs(ranges[anchor] - range) <= MAX_PATCH_DEPTH_CHANGE_M
                    ) {
                        visited[neighbor] = true
                        pending[count++] = neighbor
                    }
                }
                val x = index % width
                if (x > 0) addNeighbor(index - 1)
                if (x + 1 < width) addNeighbor(index + 1)
                if (index >= width) addNeighbor(index - width)
                if (index + width < anchors.size) addNeighbor(index + width)
            }
            if (count < MIN_SUPPORTED_CELLS || nearRange >= (closest?.nearRangeM ?: Float.POSITIVE_INFINITY)) {
                continue
            }
            val lateralM = lateralSum / count
            val forwardM = forwardSum / count
            closest = LowObstacleEvidence(
                worldX = cameraToWorld[12] + forwardM * forwardX - lateralM * forwardZ,
                worldZ = cameraToWorld[14] + forwardM * forwardZ + lateralM * forwardX,
                nearRangeM = nearRange,
                supportedCells = count,
            )
            trace?.select(pending, count, anchors, ranges, lateral, depthMm, cameraToWorld, forwardX, forwardZ)
        }
        return closest
    }

    private fun estimateFloor(candidates: FloatArray, count: Int): Float? {
        if (count < 24) return null
        candidates.sort(0, count)
        val anchor = candidates[((count - 1) * 0.30f).toInt()]
        var first = 0
        while (first < count && candidates[first] < anchor - 0.035f) first++
        var end = first
        while (end < count && candidates[end] <= anchor + 0.035f) end++
        val height = -candidates[(first + end - 1) / 2]
        return height.takeIf { end - first >= 0.30f * count && it in 0.4f..1.8f }
    }

    /** Look for current returns extending along a horizontal surface, not just one line at its height. */
    private fun confirmsReference(width: Int, height: Int, near: BooleanArray, depthMm: IntArray,
                                  lateral: FloatArray, vertical: FloatArray, forward: FloatArray): Boolean {
        val supported = BooleanArray(near.size)
        val separation = maxOf(2, minOf(width, height) / 16)
        fun checkPair(first: Int, second: Int) {
            if (!near[second]) return
            val firstM = depthMm[first] / 1000f
            val secondM = depthMm[second] / 1000f
            if (abs(vertical[first] * firstM - vertical[second] * secondM) <= 0.02f &&
                abs(forward[first] * firstM - forward[second] * secondM) >= 0.08f
            ) {
                supported[first] = true
                supported[second] = true
            }
        }
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            if (!near[i]) continue
            if (x + separation < width) checkPair(i, i + separation)
            if (y + separation < height) checkPair(i, i + separation * width)
        }
        var count = 0
        var minX = Float.POSITIVE_INFINITY
        var maxX = Float.NEGATIVE_INFINITY
        var minZ = Float.POSITIVE_INFINITY
        var maxZ = Float.NEGATIVE_INFINITY
        for (i in supported.indices) {
            if (!supported[i]) continue
            count++
            val depthM = depthMm[i] / 1000f
            val x = lateral[i] * depthM
            val z = forward[i] * depthM
            minX = minOf(minX, x)
            maxX = maxOf(maxX, x)
            minZ = minOf(minZ, z)
            maxZ = maxOf(maxZ, z)
        }
        return count >= 48 && maxX - minX >= 0.30f && maxZ - minZ >= 0.25f
    }

    private fun intersects(x: Float, y: Float, z: Float, floor: Float, farM: Float): Boolean {
        if (z <= 0) return false
        var start = NEAR / z
        var end = farM / z
        if (abs(x) > 0.000001f) end = min(end, HALF_WIDTH / abs(x))
        val low = LOW - floor
        val high = HIGH - floor
        if (abs(y) <= 0.000001f) return start <= end && low <= 0f && high >= 0f
        val a = low / y
        val b = high / y
        start = max(start, min(a, b))
        end = min(end, max(a, b))
        return start <= end
    }
}
