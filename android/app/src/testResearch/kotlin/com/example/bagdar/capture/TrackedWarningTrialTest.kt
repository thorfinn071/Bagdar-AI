package com.example.bagdar.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TrackedWarningTrialTest {
    private val warning = InspectionCue.WARNING
    private val second = TrackResult(Association.NEW, 2)
    private val continuing = TrackResult(Association.SAME, 2)
    private val ms = 1_000_000L

    private fun trial(
        policy: InterruptionPolicy, secondMs: Long = 1500, keep: Boolean = false,
    ): TrackedWarningTrial {
        val trial = TrackedWarningTrial(policy, 1500 * ms, 1500 * ms, secondMs * ms, keep)
        val first = send(trial, 100, TrackResult(Association.FIRST, 1), 1.65f)
        assertEquals(SpeechChange(warning, null, false), first)
        return trial
    }

    private fun send(
        trial: TrackedWarningTrial, timeMs: Long, track: TrackResult, range: Float? = 1.3f,
        delayNs: Long = 0, supported: Boolean = true, ordinaryWarning: Boolean = false,
    ): SpeechChange? {
        val source = timeMs * ms + 1
        val local = source + 30_000 * ms
        val patch = range?.let { LowObstacleEvidence(0f, -it, it, 12) }
        val lane = LaneObservation(LaneState.NO_OBSERVATION, "test", 1.2f, .95f, lowObstacle = patch)
        val support = if (supported && patch != null) SideInspection(source, null, source) else null
        val input = LiveDepthReading(lane, source, local, local + delayNs, support)
        return trial.update(input, track, input.decidedNs, ordinaryWarning)
    }

    @Test fun nearInterruptsAtOneMetreAndCanEscalateWhileWaiting() {
        val trial = trial(InterruptionPolicy.NEAR)
        assertNull(send(trial, 700, second, 1.001f))
        assertEquals(SpeechChange(warning, warning, true), send(trial, 800, continuing, 1f))
        for (t in 900L..2200L step 100L) assertNull(send(trial, t, continuing, .95f))
        assertEquals(InspectionCue.UNKNOWN, send(trial, 2300, continuing, .95f)?.started)
    }

    @Test fun shortCommandsUseTheOriginalOpeningWords() {
        for ((language, short) in mapOf("en" to "Stop.", "ru" to "Стоп.", "kk" to "Тоқтаңыз.")) {
            assertEquals(short, TrackedWarningTrial.shortPhrase(language))
            assertTrue(InspectionSpeech.phrase(warning, language).startsWith("$short "))
        }
    }

    @Test fun onlyAnIdentifiedSwitchCanUseTheShortCommand() {
        val trial = trial(InterruptionPolicy.NEAR, 500, true)
        assertNull(send(trial, 700, TrackResult(Association.RETURN, 1)))
        assertNull(send(trial, 800, TrackResult(Association.FIRST, 3)))
        assertEquals(SpeechChange(warning, warning, true, true), send(trial, 900, second, .95f))
        assertNull(send(trial, 1100, continuing, .95f))
        assertNull(send(trial, 1300, continuing, .95f))
        assertNull(send(trial, 1500, continuing, .95f))
        assertNull(send(trial, 1600, continuing, .95f, ordinaryWarning = true))
        assertNull(send(trial, 2399, continuing, .95f))
        assertEquals(InspectionCue.UNKNOWN, send(trial, 2400, continuing, .95f)?.started)
    }

    @Test fun shorteningAloneCanBringForwardTheFollowUpAndRestoreARepeat() {
        val trial = trial(InterruptionPolicy.NEAR, 500)
        send(trial, 700, second, .95f)
        assertNull(send(trial, 900, continuing, .95f))
        assertNull(send(trial, 1100, continuing, .95f))
        assertEquals(InspectionCue.UNKNOWN, send(trial, 1200, continuing, .95f)?.started)
        assertNull(send(trial, 1400, continuing, .95f))
        assertEquals(SpeechChange(warning, InspectionCue.UNKNOWN, false),
            send(trial, 1600, continuing, .95f, ordinaryWarning = true))
    }

    @Test fun aNewThirdTargetCanStartDuringTheSilentRemainder() {
        for (offset in listOf(-1L, 0L, 1L)) {
            val trial = trial(InterruptionPolicy.ALWAYS, 500, true)
            send(trial, 700, second, .95f)
            val change = send(trial, 1100, TrackResult(Association.NEW, 3), 1.3f, 100 * ms + offset)
            assertEquals(SpeechChange(warning, if (offset < 0) warning else null, true, true), change)
        }
    }

    @Test fun aFreshFartherSwitchCanStartAsSoonAsTheShortSoundEnds() {
        val trial = trial(InterruptionPolicy.NEAR, 500, true)
        send(trial, 700, second, .95f)
        assertNull(send(trial, 1100, TrackResult(Association.NEW, 3)))
        assertEquals(SpeechChange(warning, null, true, true),
            send(trial, 1200, TrackResult(Association.SAME, 3)))
    }

    @Test fun silentTimeCannotSuppressEscalationOrUncertainIdentity() {
        for (range in listOf(.95f, 1.30f)) {
            val trial = trial(InterruptionPolicy.ALWAYS, 500, true)
            send(trial, 700, second, range)
            assertNull(send(trial, 900, continuing, range))
            assertNull(send(trial, 1100, continuing, range))
            val track = if (range < 1f) TrackResult(Association.AMBIGUOUS) else continuing
            assertEquals(SpeechChange(warning, null, false), send(trial, 1200, track, .95f, ordinaryWarning = true))
        }
    }

    @Test fun anOrdinaryWarningThatCoincidesWithASwitchIsShortenedOnce() {
        val trial = trial(InterruptionPolicy.WAIT, 500, true)
        assertEquals(SpeechChange(warning, null, false, true),
            send(trial, 1600, second, .95f, ordinaryWarning = true))
        assertEquals(SpeechChange(warning, null, false),
            send(trial, 2200, continuing, .95f, ordinaryWarning = true))
    }

    @Test fun waitingOnlyStartsOnFreshSupportAtOrAfterCompletion() {
        val trial = trial(InterruptionPolicy.WAIT)
        assertNull(send(trial, 1200, second))
        assertNull(send(trial, 1400, continuing, delayNs = 200 * ms - 1))
        val change = send(trial, 1600, continuing)
        assertEquals(SpeechChange(warning, null, true), change)
        assertNull(send(trial, 1700, continuing))
    }

    @Test fun oneNanosecondCanChangeWhetherTheFirstPhraseWasInterrupted() {
        for (offset in -1L..1L) {
            val trial = trial(InterruptionPolicy.ALWAYS)
            val change = checkNotNull(send(trial, 1500, second, delayNs = 100 * ms + offset))
            assertEquals(warning, change.started)
            assertEquals(if (offset < 0) warning else null, change.interrupted)
        }
    }

    @Test fun ordinarySupportMustStillBeCurrentAtTheDecision() {
        for (offset in -1L..1L) {
            val trial = trial(InterruptionPolicy.WAIT)
            assertNull(send(trial, 1200, second))
            val change = send(trial, 1400, continuing, delayNs = 250 * ms + offset)
            assertEquals(offset < 0, change?.started == warning)
        }
    }

    @Test fun lostAmbiguousOrChangedSupportCannotReleaseAPendingWarning() {
        for (invalid in listOf(TrackResult(Association.MISSING), TrackResult(Association.AMBIGUOUS),
            TrackResult(Association.PENDING), TrackResult(Association.RETURN, 1),
            TrackResult(Association.FIRST, 3), TrackResult(Association.SAME, 3))) {
            val trial = trial(InterruptionPolicy.WAIT)
            assertNull(send(trial, 1300, second))
            assertNull(send(trial, 1400, invalid, if (invalid.id == 0) null else 1.3f))
            assertFalse(send(trial, 1600, continuing)?.started == warning)
        }
    }

    @Test fun missingCorroborationSilentGapAndRepeatedSourceCancelPendingSwitch() {
        for (loss in listOf("unsupported", "gap", "repeat", "reversed")) {
            val trial = trial(InterruptionPolicy.WAIT)
            assertNull(send(trial, 1300, second))
            when (loss) {
                "unsupported" -> assertNull(send(trial, 1400, continuing, supported = false))
                "repeat" -> assertNull(send(trial, 1300, continuing))
                "reversed" -> assertNull(send(trial, 1299, continuing))
            }
            if (loss != "gap") assertNull(send(trial, 1500, continuing))
            assertFalse(send(trial, 1600, continuing)?.started == warning)
        }
    }

    @Test fun returnOrExpiryCannotRestartTheFirstPhrase() {
        val trial = trial(InterruptionPolicy.ALWAYS)
        assertNull(send(trial, 300, TrackResult(Association.RETURN, 1)))
        assertNull(send(trial, 400, TrackResult(Association.FIRST, 3)))
        assertNull(send(trial, 500, second, supported = false))
        assertNull(send(trial, 600, continuing))
        assertTrue(send(trial, 2300, TrackResult(Association.NEW, 4))?.separateObstacle != true)
    }

    @Test fun laterOrdinaryNearReminderAndIndependentThirdObstacleStillWork() {
        val trial = trial(InterruptionPolicy.ALWAYS)
        assertEquals(SpeechChange(warning, warning, true), send(trial, 700, second))
        assertEquals(SpeechChange(warning, null, false), send(trial, 2200, continuing, .95f))
        assertEquals(SpeechChange(warning, warning, true),
            send(trial, 2300, TrackResult(Association.NEW, 3), .90f))
    }

    @Test fun ordinaryEscalationStillPreemptsASeparateFartherWarning() {
        val trial = trial(InterruptionPolicy.ALWAYS)
        assertEquals(SpeechChange(warning, warning, true), send(trial, 700, second))
        assertEquals(SpeechChange(warning, warning, false),
            send(trial, 800, continuing, .95f, ordinaryWarning = true))
    }

    @Test fun onlyAnUninterruptedNearMatchCanCoverAnOrdinaryRequest() {
        for (loss in listOf(false, true)) {
            val trial = trial(InterruptionPolicy.NEAR)
            assertEquals(SpeechChange(warning, warning, true), send(trial, 700, second, .95f))
            assertNull(send(trial, 800, continuing, .95f, supported = !loss))
            val resumed = send(trial, 900, continuing, .95f, ordinaryWarning = true)
            if (loss) assertEquals(SpeechChange(warning, warning, false), resumed) else assertNull(resumed)
        }
    }

    @Test fun allPoliciesAllowWarningToPreemptANeutralFollowUp() {
        for (policy in InterruptionPolicy.values()) {
            val trial = trial(policy)
            assertEquals(InspectionCue.UNKNOWN,
                send(trial, 1600, TrackResult(Association.SAME, 1), 1.65f)?.started)
            assertEquals(SpeechChange(warning, InspectionCue.UNKNOWN, true), send(trial, 1800, second))
        }
    }
}
