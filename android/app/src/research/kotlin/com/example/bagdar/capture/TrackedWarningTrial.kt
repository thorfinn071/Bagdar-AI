package com.example.bagdar.capture

internal enum class InterruptionPolicy { WAIT, NEAR, ALWAYS }

internal data class SpeechChange(
    val started: InspectionCue?,
    val interrupted: InspectionCue?,
    val separateObstacle: Boolean,
    val shortWarning: Boolean = false,
)

/**
 * Desktop comparison only. Each alternative has its own speech clock and sequence.
 * The caller supplies one ordinary detection and its ordinary-only association together.
 */
internal class TrackedWarningTrial @JvmOverloads constructor(
    private val policy: InterruptionPolicy,
    private val warningNs: Long,
    private val followUpNs: Long,
    private val secondNs: Long = warningNs,
    private val keepFollowUpTime: Boolean = false,
) {
    init {
        require(warningNs > 0 && followUpNs > 0 && secondNs in 1L..warningNs)
    }

    companion object {
        /** Research candidate only. Keep the original stop command in each language. */
        @JvmStatic
        fun shortPhrase(language: String) = InspectionSpeech.shortWarning(language)
    }

    private fun freshSequence() = SideCheckSequence(true, followUpNs, true, true)
    private var sequence = freshSequence()
    private var finishNs = 0L
    private var releaseNs = 0L
    private var warnedId = 0
    private var seenNs = 0L
    private var pendingId = 0
    private var coveringNear = false
    private var lastSourceNs = 0L
    private var lastDecisionNs = 0L

    fun update(
        reading: LiveDepthReading, track: TrackResult, nowNs: Long, ordinaryWarning: Boolean = false,
    ): SpeechChange? {
        val source = reading.sourceNs
        if (source <= lastSourceNs || nowNs < lastDecisionNs || nowNs < reading.decidedNs) {
            pendingId = 0
            coveringNear = false
            return null
        }
        val continuous = source - lastSourceNs < LiveDepthReading.RESULT_TTL_NS
        lastSourceNs = source
        lastDecisionNs = nowNs
        if (sequence.cue != null && nowNs >= releaseNs) sequence.finished()
        // A shorter sound need not bring forward the neutral follow-up. During the
        // silent remainder, a distinct confirmed switch may still start immediately.
        val holding = sequence.cue == InspectionCue.WARNING && nowNs >= finishNs
        val before = if (holding) null else sequence.cue
        val current = reading.currentAt(nowNs)
        val lane = current?.observation
        val range = lane?.lowObstacle?.nearRangeM
        val id = if (current?.inspection != null && lane?.state == LaneState.NO_OBSERVATION &&
            range != null && range in 0.75f..2f && !lane.floorFromReference &&
            (lane.validFraction ?: 0f) in 0.5f..1f && track.id > 0 &&
            (track.association == Association.NEW || track.association == Association.SAME ||
                track.association == Association.FIRST || track.association == Association.RETURN)
        ) track.id else 0
        if (id != 0 && id == warnedId) seenNs = source

        // Remember only the ID. A missing, stale or ambiguous sample drops a pending
        // switch. A timer or a return to a previous ID cannot generate a request.
        pendingId = when {
            id == 0 || id == warnedId -> 0
            track.association == Association.NEW && warnedId != 0 &&
                source - seenNs in 1L until ObstacleTracker.MEMORY_NS -> id
            continuous && track.association == Association.SAME && pendingId == id -> id
            else -> 0
        }
        var next = sequence.update(reading, nowNs)
        if (holding) next = null
        val naturalStart = next == InspectionCue.WARNING && before != InspectionCue.WARNING
        val near = range != null && range <= SideCheckSequence.NEAR_WARNING_M
        // Retain the original window only for a continuously matched near warning.
        coveringNear = coveringNear && (before == InspectionCue.WARNING || holding) && continuous && near &&
            id != 0 && id == warnedId && track.association == Association.SAME
        val preserve = ordinaryWarning && !naturalStart && !coveringNear && current?.inspection != null
        val canInterrupt = when (policy) {
            InterruptionPolicy.WAIT -> false
            InterruptionPolicy.NEAR -> near
            InterruptionPolicy.ALWAYS -> true
        }
        val separate = !naturalStart && !preserve && pendingId != 0 &&
            (before != InspectionCue.WARNING || canInterrupt)
        if (separate || preserve) {
            // Start the new object's episode on this fresh reading. A WARNING replacing
            // another WARNING is a real start even though the cue enum hasn't changed.
            sequence = freshSequence()
            next = sequence.update(reading, nowNs)
            check(next == InspectionCue.WARNING)
        }
        if (!separate && !preserve && next == before) return null
        // An ordinary warning can coincide with a confirmed switch. Shorten only
        // the first request for that switch, never the first warning or a reminder.
        val short = next == InspectionCue.WARNING && pendingId != 0 && secondNs < warningNs
        if (next == InspectionCue.WARNING) {
            coveringNear = separate && near
            warnedId = id
            seenNs = source
            pendingId = 0
        }
        if (next != null) finishNs = nowNs + when {
            short -> secondNs
            next == InspectionCue.WARNING -> warningNs
            else -> followUpNs
        }
        releaseNs = if (short && keepFollowUpTime) nowNs + warningNs else finishNs
        return SpeechChange(next, before, separate, short)
    }
}
