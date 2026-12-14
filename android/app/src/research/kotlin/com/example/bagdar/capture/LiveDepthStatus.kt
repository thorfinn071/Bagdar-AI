package com.example.bagdar.capture

internal data class LiveDepthReading(
    val observation: LaneObservation,
    val sourceNs: Long,
    val receivedNs: Long,
    val decidedNs: Long,
    val inspection: SideInspection? = null,
) {
    val processingNs: Long get() = decidedNs - receivedNs

    // ARCore source time is a separate clock. Only local elapsed time ages a result here.
    fun currentAt(nowNs: Long): LiveDepthReading? = takeIf {
        receivedNs > 0 && decidedNs >= receivedNs && nowNs >= decidedNs &&
            nowNs - receivedNs < RESULT_TTL_NS
    }

    companion object {
        const val RESULT_TTL_NS = 250_000_000L
    }
}

/** One instance per camera session, used on the capture worker. */
internal class LiveDepthOrder {
    private var lastSourceNs = 0L

    fun check(sourceNs: Long): String? {
        if (sourceNs <= 0) return "waiting_for_camera"
        if (sourceNs < lastSourceNs) return "source_clock_reversed"
        if (sourceNs == lastSourceNs) return "duplicate_camera_frame"
        lastSourceNs = sourceNs
        return null
    }
}
