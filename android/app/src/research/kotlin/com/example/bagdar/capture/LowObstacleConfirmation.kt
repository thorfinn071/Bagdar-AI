package com.example.bagdar.capture

import kotlin.math.hypot

internal data class LowObstacleEvidence(
    val worldX: Float,
    val worldZ: Float,
    val nearRangeM: Float,
    val supportedCells: Int,
)

/** Confirm nearby returns only when two fresh depth observations agree in world coordinates. */
internal class LowObstacleConfirmation {
    private var lastSourceNs = 0L
    private var lastEvidence: LowObstacleEvidence? = null

    fun observe(sourceNs: Long, evidence: LowObstacleEvidence?): Boolean {
        if (sourceNs <= lastSourceNs) {
            lastEvidence = null
            return false
        }
        val previous = lastEvidence
        val elapsedNs = sourceNs - lastSourceNs
        lastSourceNs = sourceNs
        lastEvidence = evidence
        return previous != null && evidence != null && elapsedNs <= MAX_DEPTH_GAP_NS &&
            hypot(evidence.worldX - previous.worldX, evidence.worldZ - previous.worldZ) <= MAX_PATCH_TRAVEL_M
    }

    private companion object {
        const val MAX_DEPTH_GAP_NS = 250_000_000L
        const val MAX_PATCH_TRAVEL_M = 0.20f
    }
}
