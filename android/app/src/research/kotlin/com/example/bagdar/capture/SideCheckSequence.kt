package com.example.bagdar.capture

internal enum class InspectionCue { WARNING, CHECK_LEFT, CHECK_RIGHT, UNKNOWN }

/**
 * Main thread. A new cue replaces the previous one. Null means stop any queued speech.
 * [holdUnknownWhileClosing] is a replay experiment. The live voice test keeps the default.
 */
internal class SideCheckSequence(private val holdUnknownWhileClosing: Boolean = false) {
    private class Range(val sourceNs: Long, val metres: Float)
    private var warning: LiveDepthReading? = null
    private var warningFinished = false
    private var quietSince = 0L
    private var lastQuiet = 0L
    private var lastEvidenceNs = 0L
    private val ranges = ArrayDeque<Range>()
    var cue: InspectionCue? = null
        private set
    // Read-only for replay experiments. Finishing speech does not re-arm the episode.
    val awaitingFirstWarning: Boolean get() = warning == null

    fun finished() {
        warningFinished = cue == InspectionCue.WARNING
        cue = null
    }

    fun update(reading: LiveDepthReading?, nowNs: Long): InspectionCue? {
        val current = reading?.currentAt(nowNs)
        if (holdUnknownWhileClosing) remember(current)
        val evidence = current?.inspection
        val first = warning
        // A closer hazard must preempt a side check. After a prolonged outage,
        // require a new warning before considering any new side information.
        val renewed = evidence != null && current.receivedNs - lastEvidenceNs >= 2_000_000_000L
        val closer = evidence != null && first != null &&
            range(first) > 1.15f && range(current) <= 1f
        if (evidence != null) lastEvidenceNs = current.receivedNs
        if (first == null || (cue != InspectionCue.WARNING && (renewed || closer))) {
            if (evidence != null) {
                warning = current
                warningFinished = false
                quietSince = 0L
                cue = InspectionCue.WARNING
            }
            return cue
        }

        // Re-arm after sustained observed absence, never a single missed frame.
        if (current != null && current.observation.state == LaneState.NO_OBSERVATION &&
            current.observation.lowObstacle == null
        ) {
            if (quietSince == 0L || current.sourceNs - lastQuiet !in 0L until LiveDepthReading.RESULT_TTL_NS) {
                quietSince = current.sourceNs
            }
            lastQuiet = current.sourceNs
            if (lastQuiet - quietSince >= 1_000_000_000L && cue != InspectionCue.WARNING) {
                warning = null
                quietSince = 0L
                cue = null
                warningFinished = false
                return null
            }
        } else quietSince = 0L

        if (cue == InspectionCue.WARNING) return cue
        val supported = evidence != null && evidence.episodeNs == first.inspection?.episodeNs &&
            current.sourceNs > first.sourceNs && evidence.supportStartNs <= first.sourceNs
        val next = when (if (supported) evidence?.side else null) {
            InspectionSide.LEFT -> InspectionCue.CHECK_LEFT
            InspectionSide.RIGHT -> InspectionCue.CHECK_RIGHT
            null -> InspectionCue.UNKNOWN
        }
        if (warningFinished) {
            if (nowNs - first.receivedNs !in 0L..5_000_000_000L) {
                warningFinished = false
            } else if (next != InspectionCue.UNKNOWN || !closing(first)) {
                warningFinished = false
                cue = next
            }
        } else if ((cue == InspectionCue.CHECK_LEFT || cue == InspectionCue.CHECK_RIGHT) && next != cue) {
            cue = null
        }
        return cue
    }

    // After a warning from beyond 1.15 m a nearer warning is still armed. If the
    // range fell by over 5 cm in the last 400 ms, the user has not stopped and
    // the nearer warning would cut the abstention short. Missing or stale depth
    // never holds it. The hold ends with the original five-second window.
    private fun closing(first: LiveDepthReading): Boolean =
        holdUnknownWhileClosing && range(first) > 1.15f && ranges.size >= 2 &&
            ranges.maxOf { it.metres } - ranges.last().metres > 0.05f

    private fun remember(current: LiveDepthReading?) {
        val last = ranges.lastOrNull()
        if (current != null && current.sourceNs == last?.sourceNs) return // Repeated poll.
        val metres = current?.let(::range) ?: Float.NaN
        if (current == null || !metres.isFinite() ||
            (last != null && current.sourceNs - last.sourceNs !in 1L until LiveDepthReading.RESULT_TTL_NS)
        ) ranges.clear()
        if (current == null || !metres.isFinite()) return
        ranges.addLast(Range(current.sourceNs, metres))
        while (current.sourceNs - ranges.first().sourceNs > 400_000_000L) ranges.removeFirst()
    }

    private fun range(reading: LiveDepthReading): Float =
        reading.observation.nearRangeM ?: reading.observation.lowObstacle?.nearRangeM ?: Float.NaN
}
