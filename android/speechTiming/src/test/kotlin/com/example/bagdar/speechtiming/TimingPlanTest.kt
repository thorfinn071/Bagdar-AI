package com.example.bagdar.speechtiming

import com.example.bagdar.capture.InspectionCue
import com.example.bagdar.capture.InspectionSpeech
import org.junit.Assert.*
import org.junit.Test
import java.util.PriorityQueue

class TimingPlanTest {
    private var time = 0L
    private val jobs = PriorityQueue<Pair<Long, () -> Unit>>(compareBy { it.first })
    private val sent = mutableListOf<Pair<Int, Long>>()
    private val statuses = mutableListOf<String>()
    private var reject = false
    private fun controller(steps: List<Step>) = TimingPlan(
        steps = steps,
        later = { ms, callback -> jobs.add(time + ms to callback) },
        issue = { id, _ -> sent.add(id to time); !reject },
        end = { statuses.add(it) },
    )
    private val player = controller(plan)

    private fun until(limit: Long) {
        while (jobs.isNotEmpty() && jobs.element().first <= limit) {
            val (whenMs, job) = jobs.remove()
            time = whenMs
            job()
        }
        time = limit
    }

    private fun toProbe() {
        player.start()
        for (id in 0..12) {
            assertEquals(id, sent.last().first)
            player.terminal(id, "done")
            until(time + 650L)
        }
    }

    @Test fun allLocalesUseTheSameFourCuesAndThreeTimedReplacements() {
        assertEquals(19, plan.size)
        for (cue in InspectionCue.entries) {
            assertEquals(3, plan.count { it.phase == "isolated" && it.cue == cue })
            assertEquals(3, listOf("en", "ru", "kk").map { InspectionSpeech.phrase(cue, it) }.distinct().size)
        }
        assertEquals(listOf(300L, 500L, 1000L), plan.filter { it.phase == "probe" }.map { it.offsetMs })
    }

    @Test fun replacementsRunOnScheduleAndIgnorePriorCallbacks() {
        toProbe()
        for (id in listOf(13, 15, 17)) {
            val sentAt = time
            if (id == 15) player.terminal(id, "done")
            until(sentAt + plan[id].offsetMs - 1)
            assertEquals(id, sent.last().first)
            until(time + 1)
            assertEquals(id + 1 to time, sent.last())
            player.terminal(id, "stopped")
            player.terminal(id, "error")
            assertTrue(statuses.isEmpty())
            player.terminal(id + 1, "done")
            until(time + 650)
        }
        until(60_000)
        assertEquals(plan.indices.toList(), sent.map { it.first })
        assertEquals(listOf("completed"), statuses)
    }

    @Test fun leavingDuringProbeCancelsPendingSpeech() {
        toProbe()
        player.finish("aborted")
        player.terminal(13, "done")
        until(60_000)
        assertEquals(13, sent.last().first)
        assertEquals(listOf("aborted"), statuses)
    }

    @Test fun missingTerminalTimesOut() {
        player.start()
        until(12_000)
        player.terminal(0, "done")
        until(15_000)
        assertEquals(1, sent.size)
        assertEquals(listOf("timeout"), statuses)
    }

    @Test fun shortStudyAlternatesMatchedControlsAndUsesTheOriginalStopWord() {
        assertEquals(34, shortPlan.size)
        assertEquals(Study.SHORT.steps, shortPlan)
        for ((language, text) in mapOf("en" to "Stop.", "ru" to "Стоп.", "kk" to "Тоқтаңыз.")) {
            val full = InspectionSpeech.phrase(InspectionCue.WARNING, language)
            assertEquals(3, shortPlan.count { it.phase == "isolated" && it.phrase(language) == text })
            assertEquals(3, shortPlan.count { it.phase == "isolated" && it.phrase(language) == full })
            assertEquals(full, shortPlan.first().phrase(language))
        }
        val groups = shortPlan.drop(7).chunked(3)
        assertEquals(listOf(100L, 100L, 300L, 300L, 600L, 600L, 1000L, 1000L, 1000L),
            groups.map { it[1].offsetMs })
        assertEquals(listOf(2, 3, 6, 7, 9), groups.filter { it[1].short }.map { it.first().round })
        assertEquals(listOf(9), groups.filter { it[2].short }.map { it.first().round })
        assertTrue(groups.all { !it[0].short && it[0].offsetMs == 600L })
    }

    private fun toTriples(): TimingPlan {
        val test = controller(shortPlan)
        test.start()
        for (id in 0..6) {
            test.terminal(id, "done")
            until(time + 650)
        }
        return test
    }

    @Test fun completeTriplesStayOnRequestTimeDespiteEarlyAndLateCallbacks() {
        val test = toTriples()
        for (id in 7..31 step 3) {
            val start = time
            assertEquals(id to start, sent.last())
            if (id == 7) test.terminal(id, "done")
            until(start + 599)
            assertEquals(id, sent.last().first)
            until(start + 600)
            assertEquals(id + 1 to time, sent.last())
            test.terminal(id, "stopped")
            if (id == 10) test.terminal(id + 1, "done")
            val third = start + 600 + shortPlan[id + 1].offsetMs
            until(third - 1)
            assertEquals(id + 1, sent.last().first)
            until(third)
            assertEquals(id + 2 to third, sent.last())
            test.terminal(id + 1, "flushed")
            test.terminal(id + 2, "done")
            until(third + 3000)
        }
        until(100_000)
        assertEquals(shortPlan.indices.toList(), sent.map { it.first })
        assertEquals(listOf("completed"), statuses)
    }

    @Test fun abortDuringThe100msGapNeverIssuesTheThirdRequest() {
        val test = toTriples()
        until(time + 699)
        test.finish("aborted")
        test.terminal(8, "done")
        until(60_000)
        assertEquals(8, sent.last().first)
        assertEquals(listOf("aborted"), statuses)
    }

    @Test fun missingThirdCallbackStopsBeforeTheNextGroup() {
        toTriples()
        until(time + 12_700)
        assertEquals(9, sent.last().first)
        assertEquals(listOf("timeout"), statuses)
    }

    @Test fun rejectedSpeechDoesNotContinue() {
        reject = true
        player.start()
        until(12_000)
        assertEquals(listOf("rejected"), statuses)
    }

    @Test fun unexpectedStopEndsSequence() {
        player.start()
        player.terminal(0, "stopped")
        until(12_000)
        assertEquals(listOf("unexpected_stop"), statuses)
    }
}
