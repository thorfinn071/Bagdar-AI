package com.example.bagdar.capture

import kotlin.math.hypot

/** Bounds of the selected low component's measured cell anchors in world metres. */
internal data class LowFootprint(val minX: Float, val maxX: Float, val minZ: Float, val maxZ: Float) {
    fun valid() = minX.isFinite() && maxX.isFinite() && minZ.isFinite() && maxZ.isFinite() &&
        minX <= maxX && minZ <= maxZ

    fun gap(other: LowFootprint) = hypot(
        maxOf(0f, minX - other.maxX, other.minX - maxX),
        maxOf(0f, minZ - other.maxZ, other.minZ - maxZ),
    )
}

/** Optional offline trace. No second component, unmeasured corner or 2.5 m extension is unioned in. */
internal class LowFootprintTrace {
    var bounds: LowFootprint? = null
        private set

    fun clear() { bounds = null }

    fun select(
        cells: IntArray, count: Int, anchors: IntArray, ranges: FloatArray,
        lateral: FloatArray, depthMm: IntArray, pose: FloatArray, forwardX: Float, forwardZ: Float,
    ) {
        var minX = Float.POSITIVE_INFINITY
        var maxX = Float.NEGATIVE_INFINITY
        var minZ = Float.POSITIVE_INFINITY
        var maxZ = Float.NEGATIVE_INFINITY
        for (i in 0 until count) {
            val p = anchors[cells[i]]
            val offset = lateral[p] * (depthMm[p] / 1000f)
            val x = pose[12] + ranges[p] * forwardX - offset * forwardZ
            val z = pose[14] + ranges[p] * forwardZ + offset * forwardX
            minX = minOf(minX, x)
            maxX = maxOf(maxX, x)
            minZ = minOf(minZ, z)
            maxZ = maxOf(maxZ, z)
        }
        bounds = LowFootprint(minX, maxX, minZ, maxZ)
    }
}

internal enum class Association { MISSING, AMBIGUOUS, PENDING, FIRST, NEW, SAME, RETURN }
internal data class TrackResult(val association: Association, val id: Int = 0)

/**
 * One instance per continuous world coordinate system. Shadow only.
 * Time can invalidate an association, but never proves a different obstacle.
 */
internal class ObstacleTracker {
    companion object {
        private const val MATCH_M = 0.05f
        private const val SEPARATE_M = 0.10f
        private const val MIN_SPAN_NS = 50_000_000L
        private const val FRESH_NS = 250_000_000L
        const val MEMORY_NS = 2_000_000_000L
        private const val LIMIT = 8
    }

    private class Track(val id: Int, val anchor: LowFootprint, var seen: Long) {
        var latest = anchor
    }
    private class Candidate(val track: Track?, val patch: LowFootprint, val start: Long)

    private val tracks = mutableListOf<Track>()
    private var pending: Candidate? = null
    private var active: Track? = null
    private var lastNs = 0L
    private var nextId = 1

    private fun interrupt(reason: Association): TrackResult {
        active = null
        pending = null
        return TrackResult(reason)
    }

    fun observe(sourceNs: Long, patch: LowFootprint?): TrackResult {
        if (sourceNs <= lastNs) return interrupt(Association.MISSING)
        if (sourceNs - lastNs >= FRESH_NS) interrupt(Association.MISSING)
        lastNs = sourceNs
        tracks.removeAll { sourceNs - it.seen >= MEMORY_NS }
        if (patch == null || !patch.valid()) return interrupt(Association.MISSING)

        var match: Track? = null
        for (track in tracks) {
            // Comparing with both prevents gradual drift through a chain of close returns.
            val fromAnchor = patch.gap(track.anchor)
            val fromLatest = patch.gap(track.latest)
            if (minOf(fromAnchor, fromLatest) >= SEPARATE_M) continue
            // Two samples on opposite sides of the same anchor can differ by
            // more than MATCH_M. A fully separated latest face still vetoes the match.
            if (fromAnchor > MATCH_M || fromLatest >= SEPARATE_M || match != null) {
                return interrupt(Association.AMBIGUOUS)
            }
            match = track
        }
        if (match != null && match === active) {
            match.latest = patch
            match.seen = sourceNs
            return TrackResult(Association.SAME, match.id)
        }

        active = null
        val prior = pending
        if (prior == null || prior.track !== match || patch.gap(prior.patch) > MATCH_M ||
            sourceNs - prior.start >= FRESH_NS
        ) {
            pending = Candidate(match, patch, sourceNs)
            return TrackResult(Association.PENDING)
        }
        if (sourceNs - prior.start < MIN_SPAN_NS) return TrackResult(Association.PENDING)
        pending = null
        val decision = when {
            match != null -> Association.RETURN
            tracks.isEmpty() -> Association.FIRST
            tracks.size >= LIMIT -> return interrupt(Association.AMBIGUOUS)
            else -> Association.NEW
        }
        val confirmed = match ?: Track(nextId++, prior.patch, sourceNs).also { tracks.add(it) }
        confirmed.latest = patch
        confirmed.seen = sourceNs
        active = confirmed
        return TrackResult(decision, confirmed.id)
    }
}
