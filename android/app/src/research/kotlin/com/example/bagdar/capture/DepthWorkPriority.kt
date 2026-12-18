package com.example.bagdar.capture

/**
 * Research only. One owner serializes arrivals and completions, never the computation.
 * Dispatch ordinary work first. A separate preview worker can process an immutable
 * snapshot only. Commit temporal evidence on the owner after finish accepts it.
 * No queues, joins, or waits for the optional worker. Use a new owner per session.
 */
internal class DepthWorkPriority {
    class Job internal constructor(val sourceNs: Long, val receivedNs: Long)

    private var ordinary: Job? = null
    private var preview: Job? = null
    private var lastOrdinaryNs = 0L
    private var lastPreviewNs = 0L

    fun beginOrdinary(sourceNs: Long, receivedNs: Long): Job? {
        if (ordinary != null || sourceNs <= lastOrdinaryNs || receivedNs <= 0L) return null
        lastOrdinaryNs = sourceNs
        return Job(sourceNs, receivedNs).also { ordinary = it }
    }

    fun beginPreview(sourceNs: Long, receivedNs: Long): Job? {
        if (preview != null || receivedNs <= 0L || sourceNs <= lastPreviewNs ||
            sourceNs < lastOrdinaryNs) return null
        // The same sample may fork after ordinary admission. Never start a
        // different preview while the ordinary worker is busy.
        if (ordinary != null && ordinary?.sourceNs != sourceNs) return null
        lastPreviewNs = sourceNs
        return Job(sourceNs, receivedNs).also { preview = it }
    }

    /** A superseded job still occupies its own slot until its callback arrives.
     * Rejecting a result never frees a different job. A stale ordinary result
     * must be reported as unavailable by the owner.
     */
    fun finish(job: Job, nowNs: Long): Boolean {
        when {
            ordinary === job -> ordinary = null
            preview === job -> {
                preview = null
                if (job.sourceNs < lastOrdinaryNs) return false
            }
            else -> return false
        }
        return nowNs - job.receivedNs in 0L until LiveDepthReading.RESULT_TTL_NS
    }
}
