package com.example.bagdar.capture

import kotlin.math.abs

/** A single, uninterrupted observation. An episode is not an object identity. */
internal data class SideInspection(
    val episodeNs: Long,
    val side: InspectionSide?,
    val supportStartNs: Long,
)

/** Worker-side continuity checks. A warning never waits for a side. */
internal class SideInspectionTracker {
    private var episodeNs = 0L
    private var lastSourceNs = 0L
    private var lastReceivedNs = 0L
    private var anchor: FloatArray? = null
    private var anchorRange = 0f
    private var anchorFloor = 0f
    private var low = false
    private var pending: InspectionSide? = null
    private var sinceNs = 0L
    private var count = 0

    fun observe(
        sourceNs: Long, receivedNs: Long, lane: LaneObservation, lowConfirmed: Boolean,
        pose: FloatArray?, comparison: FloorComparison?,
    ): SideInspection? {
        val gap = sourceNs - lastSourceNs
        val elapsed = receivedNs - lastReceivedNs
        if (gap <= 0 || elapsed <= 0) {
            anchor = null
            return null
        }
        lastSourceNs = sourceNs
        lastReceivedNs = receivedNs
        val isLow = lane.state == LaneState.NO_OBSERVATION && lowConfirmed && lane.lowObstacle != null
        if (lane.state != LaneState.OBSTACLE && !isLow) {
            anchor = null
            return null
        }
        val range = if (isLow) lane.lowObstacle?.nearRangeM else lane.nearRangeM
        val floor = lane.floorBelowCameraM
        if (pose == null || pose.size != 16 || pose.any { !it.isFinite() } ||
            range == null || !range.isFinite() || floor == null || !floor.isFinite() ||
            lane.floorFromReference || (lane.validFraction ?: 0f) !in 0.5f..1f
        ) {
            anchor = null
            return SideInspection(sourceNs, null, 0L)
        }
        val previous = anchor
        if (previous == null || gap >= LiveDepthReading.RESULT_TTL_NS ||
            elapsed >= LiveDepthReading.RESULT_TTL_NS || isLow != low ||
            abs(range - anchorRange) > 0.10f || abs(floor - anchorFloor) > 0.05f ||
            !stationary(previous, pose)
        ) {
            anchor = pose.copyOf()
            anchorRange = range
            anchorFloor = floor
            low = isLow
            episodeNs = sourceNs
            pending = null
            count = 0
        }
        val side = comparison?.side
        if (side == null || side != pending) {
            sinceNs = sourceNs
            pending = side
            count = 0
        }
        count++
        val stable = if (count >= 3 && sourceNs - sinceNs >= 400_000_000L) side else null
        return SideInspection(episodeNs, stable, sinceNs)
    }

    private fun stationary(a: FloatArray, b: FloatArray): Boolean {
        var distanceSquared = 0f
        for (i in 12..14) distanceSquared += (a[i] - b[i]) * (a[i] - b[i])
        if (distanceSquared > 0.05f * 0.05f) return false
        for (i in 0..8 step 4) {
            val dot = a[i] * b[i] + a[i + 1] * b[i + 1] + a[i + 2] * b[i + 2]
            if (dot < 0.99756f) return false // About four degrees from the initial view.
        }
        return true
    }
}
