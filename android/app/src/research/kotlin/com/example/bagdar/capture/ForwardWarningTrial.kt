package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.hypot

/**
 * Replay only. The Core camera analysis runs on alternate sampled ticks.
 * A centre stop can support the next intermediate tick once. This carries
 * neither depth nor a side preference. Current positive depth is mandatory.
 */
internal class RecentCentreStop {
    private var lastNs = 0L
    private var previous: FloatArray? = null

    fun observe(ns: Long, pose: FloatArray, cameraTick: Boolean, centreStop: Boolean, positive: Boolean): Boolean {
        val before = previous
        previous = null
        if (ns <= lastNs) return false
        val elapsed = ns - lastNs
        lastNs = ns
        if (pose.size != 16 || pose.any { !it.isFinite() }) return false
        if (cameraTick) {
            if (centreStop) previous = pose.copyOf()
            return false
        }
        if (before == null || !positive || elapsed >= LiveDepthReading.RESULT_TTL_NS) return false
        // Same angular tolerance as the stationary check. Limit displacement
        // to the 20 cm world matching tolerance of LowObstacleConfirmation.
        var distanceSquared = 0f
        for (i in 12..14) distanceSquared += (pose[i] - before[i]) * (pose[i] - before[i])
        if (distanceSquared > .20f * .20f) return false
        for (i in 0..8 step 4) {
            val dot = pose[i]*before[i] + pose[i+1]*before[i+1] + pose[i+2]*before[i+2]
            if (dot < .99756f) return false
        }
        return true
    }
}

/** Development comparison only. Never used to suppress a live warning or to select a side. */
internal data class ForwardTrialResult(
    val paired: Boolean,
    val centred: Boolean,
    val close: Boolean,
    val heading: String,
    val reason: String,
    val raisedPatch: Boolean = false,
)

/** One per replay session. No object labels or future poses. */
internal class ForwardWarningTrial {
    private data class Position(val time: Long, val x: Float, val z: Float)
    private val poses = ArrayDeque<Position>()
    private var lastSource = 0L
    private var previousRange: Float? = null

    fun observe(
        ns: Long, lane: LaneObservation, lowConfirmed: Boolean, pose: FloatArray,
        width: Int, depth: IntArray, confidence: IntArray, pixels: FloatArray,
        focal: FloatArray, centre: FloatArray,
    ): ForwardTrialResult {
        val gap = ns - lastSource
        if (gap !in 1L until LiveDepthReading.RESULT_TTL_NS) {
            poses.clear()
            previousRange = null
        }
        val previous = previousRange
        previousRange = null
        if (ns > lastSource) lastSource = ns
        if (gap <= 0 || lane.state == LaneState.UNAVAILABLE || pose.size != 16 ||
            pose.any { !it.isFinite() } || hypot(pose[8], pose[10]) !in .1f..1.001f
        ) {
            poses.clear()
            return ForwardTrialResult(false, false, false, "unknown", "unavailable")
        }
        val here = Position(ns, pose[12], pose[14])
        poses.addLast(here)
        while (ns - poses.first().time > 800_000_000L) poses.removeFirst()
        val axis = hypot(pose[8], pose[10])
        val fx = -pose[8] / axis
        val fz = -pose[10] / axis
        val dx = here.x - poses.first().x
        val dz = here.z - poses.first().z
        val travel = hypot(dx, dz)
        var length = 0f
        var spread = 0f
        var from = poses.first()
        for (p in poses) {
            length += hypot(p.x - from.x, p.z - from.z)
            spread = maxOf(spread, hypot(p.x - here.x, p.z - here.z))
            from = p
        }
        val heading = when {
            ns - poses.first().time < 400_000_000L -> "short"
            spread <= .05f -> "stationary"
            travel < .15f -> "short"
            travel < .9f * length || dx * fx + dz * fz < .9063078f * travel -> "turn"
            else -> "travel"
        }
        val low = lane.lowObstacle
        val ordinary = lane.state == LaneState.OBSTACLE
        val range = if (ordinary) lane.nearRangeM else low?.nearRangeM
        if (range == null || range !in .75f..2f || (!ordinary && !lowConfirmed)) {
            return ForwardTrialResult(false, false, false, heading, "no_positive")
        }
        if (ordinary) previousRange = range
        val paired = !ordinary || (previous != null && abs(range - previous) <= .20f)
        val close = range <= 1.5f
        fun result(reason: String, raised: Boolean = false) =
            ForwardTrialResult(paired, reason == "centred", close, heading, reason, raised)
        if (!paired) return result("awaiting_pair")
        if (heading == "turn" || heading == "short") return result("uncertain_heading")
        val tx = if (heading == "travel") dx / travel else fx
        val tz = if (heading == "travel") dz / travel else fz
        if (!ordinary) {
            val inside = low != null && LiveDepthLane.containsLowSupport(low, here.x, here.z, floatArrayOf(tx, tz))
            return result(if (inside) "centred" else "off_axis_low")
        }
        // A sliver at the optical edge can be a chair beside the route. Look for
        // actual support in the inner 40 cm and the estimated 80 cm travel lane.
        val floor = lane.floorBelowCameraM ?: return result("missing_floor")
        val hits = ByteArray(depth.size)
        var cells = 0
        var raised = 0
        var behind = 0
        var tallReturn = false
        fun square(i: Int, flag: Int): Boolean = i >= width && i % width != 0 &&
            hits[i].toInt() and hits[i-1].toInt() and hits[i-width].toInt() and
            hits[i-width-1].toInt() and flag != 0
        for (i in depth.indices) {
            if (depth[i] !in 1..65535 || confidence[i] !in 200..255) continue
            val u = (pixels[2 * i] - centre[0]) / focal[0]
            val v = (centre[1] - pixels[2 * i + 1]) / focal[1]
            val d = depth[i] * .001f
            val y = floor + (pose[1] * u + pose[5] * v - pose[9]) * d
            val x = (pose[0] * u + pose[4] * v - pose[8]) * d
            val z = (pose[2] * u + pose[6] * v - pose[10]) * d
            val ahead = fx * x + fz * z
            // A low profile requires positive measurements behind and above
            // the central patch. Missing upper returns cannot establish this.
            if (ahead > range + .20f) {
                val scale = range / ahead
                if (abs(fx*z - fz*x) * scale <= .20f &&
                    floor + (y - floor) * scale in .55f..1.30f
                ) {
                    hits[i] = 4
                    if (square(i, 4)) behind++
                }
                continue
            }
            if (y !in .15f..1.30f) continue
            if (y >= .55f && ahead > 0 && abs(fx*z - fz*x) <= .20f) tallReturn = true
            if (ahead !in .75f..2f || abs(ahead - range) > .20f ||
                abs(fx * z - fz * x) > .20f || abs(tx * z - tz * x) > .40f ||
                tx * x + tz * z !in .75f..2f
            ) continue
            hits[i] = if (y < .55f) 3 else 1
            if (square(i, 1)) cells++
            if (square(i, 2)) raised++
        }
        if (cells < 8) return result("edge_or_sparse")
        return result("centred", !tallReturn && raised >= 8 && behind >= 8)
    }
}
