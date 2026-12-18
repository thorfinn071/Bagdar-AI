package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.hypot

/** Offline only. Time to the plane of a measured point if it stays fixed and the phone
 * continues straight at its fitted speed. No estimate implies no extra request. */
internal data class ApproachEstimate(
    val reason: String,
    val speedMps: Double? = null,
    val kind: String? = null,
    val x: Float? = null,
    val z: Float? = null,
    val seconds: Double? = null,
) {
    // A zero horizon is the fixed-distance control on the same eligible pairs.
    fun admits(horizonMs: Int, remainingM: Double = 0.0): Boolean {
        if (reason != "extended" || seconds == null || speedMps == null) return false
        return horizonMs == 0 || (seconds - remainingM / speedMps) * 1000 <= horizonMs
    }
}

/** New instance for each recording. Pose and matched depth are the only motion inputs. */
internal class ApproachSpeedTrial(private val scaleStepByTime: Boolean = false) {
    private data class Pose(val ns: Long, val x: Float, val z: Float, val fx: Float, val fz: Float)
    private data class Point(val kind: String, val x: Float, val z: Float)
    private val history = ArrayDeque<Pose>()
    private var previous: Point? = null
    private var lastNs = 0L

    // Offline cadence comparison. At intervals below 100 ms, test the same
    // minimum forward speed (0.1 m/s). Preserve the 1 cm rule at longer gaps.
    private fun minimumStep(elapsedNs: Long): Double =
        if (scaleStepByTime) minOf(.01, elapsedNs * 1e-10) else .01

    private fun reset() {
        history.clear()
        previous = null
    }

    fun observe(
        ns: Long, pose: FloatArray, available: Boolean, normal: LaneObservation, extended: LaneObservation,
        chairX: Float?, chairZ: Float?,
    ): ApproachEstimate {
        val gap = ns - lastNs
        if (ns <= lastNs) {
            reset()
            return ApproachEstimate("out_of_order")
        }
        lastNs = ns
        if (!available || normal.state == LaneState.UNAVAILABLE || extended.state == LaneState.UNAVAILABLE ||
            extended.floorFromReference || extended.floorBelowCameraM?.isFinite() != true ||
            (extended.validFraction ?: 0f) !in .5f..1f || pose.size != 16 || pose.any { !it.isFinite() } ||
            hypot(pose[8], pose[10]) !in .1f..1.001f
        ) {
            reset()
            return ApproachEstimate("unavailable")
        }
        val axis = hypot(pose[8], pose[10])
        val here = Pose(ns, pose[12], pose[14], -pose[8] / axis, -pose[10] / axis)
        val last = history.lastOrNull()
        if (last != null && (gap >= LiveDepthReading.RESULT_TTL_NS ||
                hypot(here.x - last.x, here.z - last.z) > .50f ||
                here.fx * last.fx + here.fz * last.fz < .9396926f)) reset()
        history.addLast(here)
        while (ns - history.first().ns > 800_000_000L) history.removeFirst()
        val before = previous
        previous = null
        if (history.size < 3 || ns - history.first().ns < 400_000_000L) return ApproachEstimate("short")

        // Fit horizontal velocity against actual sample times relative to now.
        val mean = history.sumOf { (it.ns - ns) * 1e-9 } / history.size
        var variance = 0.0
        var vx = 0.0
        var vz = 0.0
        for (p in history) {
            val dt = (p.ns - ns) * 1e-9 - mean
            variance += dt * dt
            vx += dt * (p.x - here.x)
            vz += dt * (p.z - here.z)
        }
        val speed = hypot(vx, vz) / variance
        if (!speed.isFinite() || speed < .1) return ApproachEstimate("slow_or_paused")
        val tx = vx / (speed * variance)
        val tz = vz / (speed * variance)
        var steps = 0
        var prev = history.first()
        for (p in history) {
            val dx = here.x - p.x
            val dz = here.z - p.z
            if (p.fx * tx + p.fz * tz < .9396926 || abs(dx * tz - dz * tx) > .08)
                return ApproachEstimate("turn_or_pan")
            if ((p.x - prev.x) * tx + (p.z - prev.z) * tz > minimumStep(p.ns - prev.ns)) steps++
            prev = p
        }
        val start = history.first()
        if (steps < 2 || last == null || (here.x - last.x) * tx + (here.z - last.z) * tz <= minimumStep(gap) ||
            (here.x - start.x) * tx + (here.z - start.z) * tz < .15)
            return ApproachEstimate("insufficient_progress")

        val low = extended.lowObstacle
        val ordinary = extended.state == LaneState.OBSTACLE
        val near = if (ordinary) extended.nearRangeM else low?.nearRangeM
        if (near == null || near !in .75f..2.50f) return ApproachEstimate("no_range", speed)
        val point = when {
            !ordinary && low != null -> Point("low", low.worldX, low.worldZ)
            ordinary && chairX != null && chairZ != null -> Point("chair", chairX, chairZ)
            else -> return ApproachEstimate("unmatched", speed)
        }
        val dx = point.x - here.x
        val dz = point.z - here.z
        val optical = dx * here.fx + dz * here.fz
        val travel = dx * tx + dz * tz
        if (optical !in .75f..2.50f || travel !in .75..2.50 || abs(optical - near) > .40f ||
            abs(dx * here.fz - dz * here.fx) > .40f || abs(dx * tz - dz * tx) > .40)
            return ApproachEstimate("outside_lane", speed)
        previous = point
        if (before == null || point.kind != before.kind ||
            hypot(point.x - before.x, point.z - before.z) > .20f)
            return ApproachEstimate("awaiting_pair", speed, point.kind, point.x, point.z)

        // Never use the extra half metre to bypass an existing in-lane observation.
        val extra = near > 2f && normal.state == LaneState.NO_OBSERVATION && normal.lowObstacle == null
        return ApproachEstimate(if (extra) "extended" else "inside", speed, point.kind, point.x, point.z,
            travel / speed)
    }
}
