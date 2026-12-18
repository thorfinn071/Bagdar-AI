package com.example.bagdar.capture

/**
 * Main thread. A new cue replaces the previous one. Null means stop any queued speech.
 * These options are replay experiments. The live voice test keeps the defaults.
 */
internal class SideCheckSequence @JvmOverloads constructor(
    private val holdUnknownWhileClosing: Boolean = false,
    private val unknownDurationNs: Long? = null,
    private val finishUnknownOnRearm: Boolean = false,
    private val holdAcrossRenewalGap: Boolean = false,
) {
    private class Range(val sourceNs: Long, val metres: Float)
    private var warning: LiveDepthReading? = null
    private var warningFinished = false
    private var justFinishedWarning = false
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
        justFinishedWarning = warningFinished
        cue = null
    }

    fun update(reading: LiveDepthReading?, nowNs: Long): InspectionCue? {
        val firstFollowUpTick = justFinishedWarning
        justFinishedWarning = false
        val current = reading?.currentAt(nowNs)
        if (holdUnknownWhileClosing) remember(current)
        val evidence = current?.inspection
        val first = warning
        // A closer hazard must preempt a side check. After a prolonged outage,
        // require a new warning before considering any new side information.
        val renewed = evidence != null && current.receivedNs - lastEvidenceNs >= RENEWAL_NS
        val closer = evidence != null && first != null &&
            range(first) > ARM_NEAR_M && range(current) <= NEAR_WARNING_M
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
                warningFinished = false
                // Reset detection immediately. An already playing, non-directional
                // phrase may finish, but new evidence preempts it via first == null.
                if (!finishUnknownOnRearm || cue != InspectionCue.UNKNOWN) cue = null
                return cue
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
                return cue
            }
            if (next == InspectionCue.UNKNOWN) {
                if (renewalRisk(first, current, nowNs)) return cue
                if (closing(first) && !(firstFollowUpTick && fitsBeforeWarning(nowNs))) return cue
            }
            warningFinished = false
            cue = next
        } else if ((cue == InspectionCue.CHECK_LEFT || cue == InspectionCue.CHECK_RIGHT) && next != cue) {
            cue = null
        }
        return cue
    }

    // Replay only. A range can stay visible after corroboration stops.
    // While a nearer warning is armed, wait if a renewed warning could
    // interrupt UNKNOWN. Keep the existing response to missing range.
    private fun renewalRisk(first: LiveDepthReading, current: LiveDepthReading?, nowNs: Long): Boolean {
        if (!holdAcrossRenewalGap || unknownDurationNs == null || current == null ||
            !range(current).isFinite() || range(first) <= ARM_NEAR_M
        ) return false
        val gap = nowNs - lastEvidenceNs
        return gap >= LiveDepthReading.RESULT_TTL_NS && unknownDurationNs >= RENEWAL_NS - gap
    }

    // A range decrease can precede another warning. It does not identify
    // the obstacle or prove the user is moving. Missing depth ends the hold.
    private fun closing(first: LiveDepthReading): Boolean =
        holdUnknownWhileClosing && range(first) > ARM_NEAR_M && ranges.size >= 2 &&
            ranges.maxOf { it.metres } - ranges.last().metres > 0.05f

    // Replay only. On the original follow-up tick, allow a measured slow
    // approach enough time for the whole phrase plus one freshness interval.
    // Once held, do not start it partway through a changing approach.
    private fun fitsBeforeWarning(nowNs: Long): Boolean {
        val duration = unknownDurationNs ?: return false
        if (duration !in 1L until RENEWAL_NS || ranges.size < 3) return false
        val budget = duration + LiveDepthReading.RESULT_TTL_NS
        val evidenceAge = nowNs - lastEvidenceNs
        if (evidenceAge !in 0L until (RENEWAL_NS - budget)) return false
        val first = ranges.first()
        val last = ranges.last()
        val span = last.sourceNs - first.sourceNs
        if (span < LiveDepthReading.RESULT_TTL_NS || ranges.zipWithNext().any { (a, b) -> b.metres > a.metres }) {
            return false
        }
        val drop = (first.metres - last.metres).toDouble()
        return last.metres - drop * budget / span > NEAR_WARNING_M
    }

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

    companion object {
        private const val RENEWAL_NS = 2_000_000_000L
        private const val ARM_NEAR_M = 1.15f
        const val NEAR_WARNING_M = 1f
    }
}
