package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SideCheckSequenceTest {
    private val left = FloorComparison(PatchState.FLOOR, PatchState.OBSTRUCTION)
    private val right = FloorComparison(PatchState.OBSTRUCTION, PatchState.FLOOR)
    private val pose = FloatArray(16) { if (it % 5 == 0) 1f else 0f }
    private val obstacle = LaneObservation(LaneState.OBSTACLE, "test", 1.1f, 0.9f, 16, 1.5f)
    private val empty = LaneObservation(LaneState.NO_OBSERVATION, "test", 1.1f, 0.9f)
    private var tracker = SideInspectionTracker()
    private val voice = SideCheckSequence()

    private fun frame(
        ms: Long, comparison: FloorComparison? = left, lane: LaneObservation = obstacle,
        camera: FloatArray = pose, low: Boolean = false, receivedMs: Long = ms,
    ): LiveDepthReading {
        val time = ms * 1_000_000L + 1
        val received = 30_000_000_000L + receivedMs * 1_000_000L
        val inspection = tracker.observe(time, received, lane, low, camera, comparison)
        return LiveDepthReading(lane, time, received, received + 100, inspection)
    }

    private fun speak(frame: LiveDepthReading) = voice.update(frame, frame.decidedNs)

    @Test fun onlySustainedObservedAbsenceReopensInitialWarning() {
        assertTrue(voice.awaitingFirstWarning)
        assertEquals(InspectionCue.WARNING, speak(frame(0)))
        voice.finished()
        assertFalse(voice.awaitingFirstWarning)
        voice.update(null, 30_200_000_000L)
        assertFalse(voice.awaitingFirstWarning)
        for (ms in 400L..1200L step 200L) speak(frame(ms, lane = empty))
        assertFalse(voice.awaitingFirstWarning)
        speak(frame(1400L, lane = empty))
        assertTrue(voice.awaitingFirstWarning)
    }

    @Test fun warningFirstThenOneSideAfterSpeechCompletes() {
        assertEquals(InspectionCue.WARNING, speak(frame(0)))
        assertNull(frame(200).inspection?.side)
        assertEquals(InspectionCue.WARNING, speak(frame(400)))
        voice.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speak(frame(600)))
        voice.finished()
        assertNull(speak(frame(800)))
        assertNull(speak(frame(900, right)))
    }

    @Test fun confirmedLowObstacleCanTriggerRightCheck() {
        val low = empty.copy(lowObstacle = LowObstacleEvidence(0f, -1.5f, 1.5f, 10))
        assertNull(speak(frame(0, right, low)))
        assertEquals(InspectionCue.WARNING, speak(frame(100, right, low, low = true)))
        frame(300, right, low, low = true)
        voice.finished()
        assertEquals(InspectionCue.CHECK_RIGHT, speak(frame(500, right, low, low = true)))
    }

    @Test fun noSideWithoutPositiveCurrentSupport() {
        assertNull(speak(frame(0, lane = empty)))
        assertNull(speak(frame(100, lane = LiveDepthLane.unavailable("tracking"))))
        assertEquals(InspectionCue.WARNING, speak(frame(200, comparison = null)))
        frame(400, null)
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(frame(600, null)))
    }

    @Test fun staleOrRepeatedFrameCannotCompleteTheComparison() {
        val first = frame(0)
        assertNull(voice.update(first, first.receivedNs + LiveDepthReading.RESULT_TTL_NS))
        assertNull(frame(0, receivedMs = 100).inspection)
        val next = frame(200)
        assertEquals(InspectionCue.WARNING, speak(next))
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(next))
        assertNull(frame(500).inspection?.side)
        assertNull(frame(400, receivedMs = 600).inspection)
    }

    @Test fun driftAndRotationInvalidateTheOriginalWarningEvenAfterRestabilizing() {
        assertEquals(InspectionCue.WARNING, speak(frame(0)))
        frame(200, camera = pose.copyOf().also { it[12] = 0.04f })
        val moved = pose.copyOf().also { it[12] = 0.08f }
        frame(400, camera = moved)
        frame(600, camera = moved)
        val latest = frame(800, camera = moved)
        assertEquals(InspectionSide.LEFT, latest.inspection?.side)
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(latest))
        val turned = moved.copyOf().also { it[0] = 0f; it[2] = -1f; it[8] = 1f; it[10] = 0f }
        assertNull(frame(900, camera = turned).inspection?.side)
    }

    @Test fun changingTheSideOrLosingTheObservationWithdrawsTheCue() {
        speak(frame(0))
        frame(200)
        voice.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speak(frame(400)))
        assertNull(speak(frame(500, right)))
        frame(700, right)
        assertNull(speak(frame(900, right)))
        assertNull(speak(frame(1000, lane = LiveDepthLane.unavailable("lost"))))
        assertNull(speak(frame(1100)))
        for (i in 12L..22L) assertNull(speak(frame(i * 100, lane = empty)))
        assertEquals(InspectionCue.WARNING, speak(frame(2300)))
    }

    @Test fun lostDepthBetweenUiPollsBreaksContinuity() {
        speak(frame(0))
        frame(100, lane = LiveDepthLane.unavailable("lost"))
        frame(200)
        frame(400)
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(frame(600)))
    }

    @Test fun nearerHazardPreemptsSideSpeechAndLongLossNeedsANewWarning() {
        speak(frame(0))
        frame(200)
        voice.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speak(frame(400)))
        assertEquals(InspectionCue.WARNING, speak(frame(500, null, obstacle.copy(nearRangeM = 0.9f))))
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(frame(600, null, obstacle.copy(nearRangeM = 0.9f))))
        voice.finished()
        assertNull(speak(frame(900, lane = LiveDepthLane.unavailable("lost"))))
        assertEquals(InspectionCue.WARNING, speak(frame(2700)))
    }

    @Test fun changingSidesDuringWarningCannotQueueAReversal() {
        speak(frame(0))
        frame(100, right)
        frame(300, right)
        voice.finished()
        assertEquals(InspectionCue.UNKNOWN, speak(frame(500, right)))
    }

    @Test fun expiredEvidenceCancelsSpeechAndNeverResumesASide() {
        speak(frame(0))
        frame(200)
        voice.finished()
        val latest = frame(400)
        assertEquals(InspectionCue.CHECK_LEFT, speak(latest))
        assertNull(voice.update(latest, latest.receivedNs + LiveDepthReading.RESULT_TTL_NS))
        assertNull(speak(frame(700)))
    }

    @Test fun warningsDoNotDependOnGoodCoverageAndAStalledWarningCannotReleaseASide() {
        val weak = obstacle.copy(validFraction = 0.1f)
        assertEquals(InspectionCue.WARNING, speak(frame(0, lane = weak)))
        // Camera updates continue while only the speech callback is delayed.
        // A gap in both is a separate recovery case that requires a new warning.
        for (i in 1L..25L) assertEquals(InspectionCue.WARNING, speak(frame(i * 200)))
        voice.finished()
        assertNull(speak(frame(5100)))
    }

    @Test fun aSuspendedConsumerRestartsWithTheWarningEvenIfTheWorkerStayedActive() {
        speak(frame(0))
        for (i in 1L..25L) frame(i * 200)
        voice.finished()
        assertEquals(InspectionCue.WARNING, speak(frame(5100)))
    }

    // Replay experiment. A warning from 1.95 m, then an approach at 1 m/s.
    private fun approach(sequence: SideCheckSequence, until: Long): List<InspectionCue?> {
        val cues = mutableListOf<InspectionCue?>()
        for (ms in 0L..until step 100L) {
            val reading = frame(ms, null, obstacle.copy(nearRangeM = 1.95f - ms / 1000f))
            if (ms == 300L) sequence.finished()
            cues += sequence.update(reading, reading.decidedNs)
        }
        return cues
    }

    @Test fun defaultSequenceStillStartsTheUnknownThatTheNearerWarningCutsShort() {
        val cues = approach(voice, 1000L)
        assertEquals(InspectionCue.UNKNOWN, cues[3])
        assertEquals(InspectionCue.WARNING, cues[10])
    }

    @Test fun heldUnknownGivesWayToTheNearerWarningAndThenFollowsIt() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        val cues = approach(held, 1000L)
        assertEquals(List(3) { InspectionCue.WARNING } + List(7) { null } + InspectionCue.WARNING, cues)
        held.finished()
        val stopped = frame(1100, null, obstacle.copy(nearRangeM = 0.9f))
        assertEquals(InspectionCue.UNKNOWN, held.update(stopped, stopped.decidedNs))
    }

    @Test fun heldUnknownIsReleasedOnceTheRangeSettles() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        val cues = (0L..800L step 100L).map { ms ->
            val reading = frame(ms, null, obstacle.copy(nearRangeM = maxOf(1.5f, 1.9f - ms / 1000f)))
            if (ms == 300L) held.finished()
            held.update(reading, reading.decidedNs)
        }
        // 1.6 m at 300 ms is still in the 400 ms window at 700 ms.
        assertEquals(List(3) { InspectionCue.WARNING } + List(5) { null } + InspectionCue.UNKNOWN, cues)
    }

    @Test fun missingDepthNeverHoldsTheUnknown() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        assertNull(approach(held, 400L)[4])
        assertEquals(InspectionCue.UNKNOWN, speakTo(held, frame(500, null, LiveDepthLane.unavailable("lost"))))
    }

    @Test fun staleDepthNeverHoldsTheUnknown() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        assertNull(approach(held, 400L)[4])
        val last = frame(500, null, obstacle.copy(nearRangeM = 1.45f))
        assertNull(held.update(last, last.decidedNs))
        assertEquals(InspectionCue.UNKNOWN, held.update(last, last.receivedNs + LiveDepthReading.RESULT_TTL_NS))
    }

    @Test fun heldUnknownExpiresWithTheFollowUpWindow() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        // 1.8 cm per 100 ms stays above the nearer-warning range for five seconds.
        for (ms in 0L..5000L step 100L) {
            val reading = frame(ms, null, obstacle.copy(nearRangeM = 1.95f - 0.18f * ms / 1000f))
            if (ms == 300L) held.finished()
            val cue = held.update(reading, reading.decidedNs)
            if (ms >= 300L) assertNull("$ms ms", cue)
        }
        for (ms in 5100L..6000L step 100L) assertNull(speakTo(held, frame(ms, null, obstacle.copy(nearRangeM = 1.15f))))
    }

    @Test fun noHoldWithoutAnArmedNearerWarning() {
        val held = SideCheckSequence(holdUnknownWhileClosing = true)
        assertEquals(InspectionCue.WARNING, speakTo(held, frame(0, null, obstacle.copy(nearRangeM = 1.1f))))
        speakTo(held, frame(100, null, obstacle.copy(nearRangeM = 1.0f)))
        held.finished()
        assertEquals(InspectionCue.UNKNOWN, speakTo(held, frame(200, null, obstacle.copy(nearRangeM = 0.9f))))
    }

    private fun speakTo(sequence: SideCheckSequence, frame: LiveDepthReading) = sequence.update(frame, frame.decidedNs)

    private fun slowApproach(
        durationMs: Long?,
        untilMs: Long = 1500L,
        lastSupportMs: Long = 1500L,
        speed: Float = .25f,
    ): SideCheckSequence {
        val sequence = SideCheckSequence(true, durationMs?.times(1_000_000L))
        for (ms in 0L..untilMs step 100L) {
            val reading = frame(ms, null, obstacle.copy(nearRangeM = 1.95f - speed * ms / 1000f))
            if (ms == untilMs) sequence.finished()
            speakTo(sequence, if (ms <= lastSupportMs) reading else reading.copy(inspection = null))
        }
        return sequence
    }

    @Test fun shortPhraseFitsOnSlowApproachAndCloserWarningCanStillPreemptIt() {
        val sequence = slowApproach(1500)
        assertEquals(InspectionCue.UNKNOWN, sequence.cue)
        val sudden = frame(1600, null, obstacle.copy(nearRangeM = .95f))
        assertEquals(InspectionCue.WARNING, speakTo(sequence, sudden))
    }

    @Test fun noDurationEstimateKeepsOriginalHold() {
        assertNull(slowApproach(null).cue)
    }

    @Test fun longPhraseStillWaitsOnSlowApproach() {
        assertNull(slowApproach(2000).cue)
    }

    @Test fun missingRecentEvidenceCanRenewTheWarningBeforeThePhraseEnds() {
        assertNull(slowApproach(1500, lastSupportMs = 1200).cue)
    }

    @Test fun noForecastFromTwoHundredMillisecondsOfMovement() {
        assertNull(slowApproach(1000, untilMs = 200, speed = .3f).cue)
    }

    @Test fun slowingDownCannotStartAPhraseMidHold() {
        val sequence = slowApproach(1000, untilMs = 500L, speed = .7f)
        assertNull(sequence.cue)
        for (ms in 600L..900L step 100L) {
            val reading = frame(ms, null, obstacle.copy(nearRangeM = 1.6f - .2f * (ms - 500) / 1000f))
            assertNull(speakTo(sequence, reading))
        }
    }

    @Test fun sideCheckWithContinuousSupportDoesNotWaitForSpeechBudget() {
        val sequence = SideCheckSequence(true, 1_500_000_000L)
        speakTo(sequence, frame(0))
        speakTo(sequence, frame(200))
        sequence.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speakTo(sequence, frame(400)))
    }

    private fun afterWarning(durationMs: Long? = 1500, distance: Float = 1.5f, guard: Boolean = true) =
        SideCheckSequence(true, durationMs?.times(1_000_000L), true, guard).also {
            tracker = SideInspectionTracker() // Each comparison starts its clock at zero.
            assertEquals(InspectionCue.WARNING, speakTo(it, frame(0, null, obstacle.copy(nearRangeM = distance))))
            it.finished()
        }

    private fun unsupported(ms: Long) = frame(ms, null).copy(inspection = null)

    @Test fun visibleRangeDoesNotRefreshConfirmationOrDelayRenewal() {
        val sequence = afterWarning()
        assertNull(speakTo(sequence, unsupported(500)))
        assertNull(speakTo(sequence, unsupported(1900)))
        assertEquals(InspectionCue.WARNING, speakTo(sequence, frame(2000, null)))
    }

    @Test fun gapRequiresStaleConfirmationAndAConflictWithThePhrase() {
        assertEquals(InspectionCue.UNKNOWN, speakTo(afterWarning(), unsupported(499)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(afterWarning(2500), unsupported(249)))
        assertNull(speakTo(afterWarning(2500), unsupported(250)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(afterWarning(null), unsupported(1000)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(afterWarning(guard = false), unsupported(1000)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(afterWarning(distance = 1.15f), unsupported(1000)))
    }

    @Test fun supportCanReleaseAHoldButNearWarningHasPriority() {
        val released = afterWarning()
        assertNull(speakTo(released, unsupported(1000)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(released, frame(1100, null)))
        val interrupted = afterWarning()
        assertNull(speakTo(interrupted, unsupported(1000)))
        assertEquals(InspectionCue.WARNING,
            speakTo(interrupted, frame(1100, null, obstacle.copy(nearRangeM = 1f))))
    }

    @Test fun renewalHoldKeepsSupportedSideChecks() {
        val sequence = SideCheckSequence(true, 2_500_000_000L, true, true)
        speakTo(sequence, frame(0))
        speakTo(sequence, frame(200))
        sequence.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speakTo(sequence, frame(400)))
    }

    @Test fun missingRangeStillAllowsNeutralUncertaintyAndPendingMessagesExpire() {
        val unavailable = LiveDepthLane.unavailable("test")
        val sequence = afterWarning()
        assertNull(speakTo(sequence, unsupported(1000)))
        assertEquals(InspectionCue.UNKNOWN, speakTo(sequence, frame(1100, null, unavailable)))
        // The wait cannot guarantee completion. Returning evidence still takes priority.
        assertEquals(InspectionCue.WARNING, speakTo(sequence, frame(2000, null)))
        val expired = afterWarning()
        assertNull(speakTo(expired, unsupported(4900)))
        assertNull(speakTo(expired, frame(5100, null, unavailable)))
    }

    private fun rearmDuringUnknown(): SideCheckSequence {
        val sequence = SideCheckSequence(true, 1_500_000_000L, finishUnknownOnRearm = true)
        assertEquals(InspectionCue.WARNING, speakTo(sequence, frame(0, null)))
        sequence.finished()
        for (ms in 100L..1100L step 100L) {
            assertEquals(InspectionCue.UNKNOWN, speakTo(sequence, frame(ms, null, empty)))
        }
        assertTrue(sequence.awaitingFirstWarning)
        return sequence
    }

    @Test fun rearmDoesNotRestartTheNeutralPhraseAfterCompletion() {
        val sequence = rearmDuringUnknown()
        sequence.finished()
        assertNull(speakTo(sequence, frame(1200, null, empty)))
    }

    @Test fun newObstacleImmediatelyPreemptsFinishingPhraseAfterRearm() {
        val sequence = rearmDuringUnknown()
        assertEquals(InspectionCue.WARNING, speakTo(sequence, frame(1200)))
    }

    @Test fun finishingNeutralSpeechDoesNotKeepAStaleDirectionAlive() {
        val sequence = SideCheckSequence(true, 1_500_000_000L, finishUnknownOnRearm = true)
        speakTo(sequence, frame(0))
        speakTo(sequence, frame(200))
        sequence.finished()
        assertEquals(InspectionCue.CHECK_LEFT, speakTo(sequence, frame(400)))
        assertNull(speakTo(sequence, frame(500, null, empty)))
    }

    @Test fun phrasesAskForAStationaryCheckInAllThreeLanguages() {
        for ((language, words) in mapOf("en" to ("left" to "right"), "ru" to ("слева" to "справа"),
            "kk" to ("сол жақ" to "оң жақ"))) {
            val l = SideCheckVoice.phrase(InspectionCue.CHECK_LEFT, language)
            val r = SideCheckVoice.phrase(InspectionCue.CHECK_RIGHT, language)
            val unknown = SideCheckVoice.phrase(InspectionCue.UNKNOWN, language)
            assertTrue(l.contains(words.first) && r.contains(words.second))
            assertFalse(unknown.contains(words.first) || unknown.contains(words.second))
        }
    }
}
