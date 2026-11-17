package com.example.bagdar.capture

import kotlin.math.abs
import kotlin.math.hypot

/** Research replay experiment. A reference never replaces current-frame floor evidence. */
internal class LiveFloorContinuity {
    private data class Reference(val timestampNs: Long, val floorY: Float, val cameraX: Float, val cameraZ: Float)

    private var lastSourceNs = 0L
    private var lastDirect: Reference? = null
    private var confirmed: Reference? = null

    fun observe(
        sourceNs: Long, width: Int, height: Int, depthMm: IntArray, confidence: IntArray,
        imageCoordinates: FloatArray, focalLength: FloatArray, principalPoint: FloatArray,
        cameraToWorld: FloatArray,
    ): LaneObservation {
        require(cameraToWorld.size == 16)
        if (sourceNs <= 0 || sourceNs <= lastSourceNs || cameraToWorld.any { !it.isFinite() }) {
            lastDirect = null
            confirmed = null
            return LiveDepthLane.unavailable("invalid_reference_input")
        }
        lastSourceNs = sourceNs
        val cameraX = cameraToWorld[12]
        val cameraY = cameraToWorld[13]
        val cameraZ = cameraToWorld[14]
        val reference = confirmed?.takeIf {
            sourceNs - it.timestampNs <= MAX_REFERENCE_AGE_NS &&
                hypot(cameraX - it.cameraX, cameraZ - it.cameraZ) <= MAX_REFERENCE_TRAVEL_M
        }
        confirmed = reference
        val result = LiveDepthLane.observe(width, height, depthMm, confidence, imageCoordinates,
            focalLength, principalPoint, cameraToWorld, reference?.let { cameraY - it.floorY })
        val floor = result.floorBelowCameraM
        val direct = if (floor != null && !result.floorFromReference) {
            Reference(sourceNs, cameraY - floor, cameraX, cameraZ)
        } else null
        val previous = lastDirect
        if (direct != null && previous != null && sourceNs - previous.timestampNs <= DIRECT_PAIR_MAX_GAP_NS &&
            abs(direct.floorY - previous.floorY) <= 0.06f
        ) {
            confirmed = direct
        } else if (direct != null && reference != null && abs(direct.floorY - reference.floorY) > 0.06f) {
            confirmed = null
        }
        lastDirect = direct
        return result
    }

    private companion object {
        const val DIRECT_PAIR_MAX_GAP_NS = 250_000_000L
        const val MAX_REFERENCE_AGE_NS = 3_000_000_000L
        const val MAX_REFERENCE_TRAVEL_M = 0.75f
    }
}
