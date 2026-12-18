package com.example.bagdar.speechtiming

import com.example.bagdar.capture.InspectionCue
import com.example.bagdar.capture.InspectionSpeech

internal data class Step(
    val cue: InspectionCue,
    val phase: String,
    val round: Int = 0,
    val offsetMs: Long = 0,
    val short: Boolean = false,
) {
    val code get() = if (short) "SHORT" else cue.name
    val timed get() = phase == "probe" || phase == "lead" || phase == "second"

    fun phrase(language: String) = if (short) InspectionSpeech.shortWarning(language)
        else InspectionSpeech.phrase(cue, language)
}

internal val plan = buildList {
    add(Step(InspectionCue.WARNING, "first"))
    for (round in 1..3) {
        for (cue in listOf(InspectionCue.WARNING, InspectionCue.UNKNOWN,
            InspectionCue.CHECK_LEFT, InspectionCue.CHECK_RIGHT)) {
            add(Step(cue, "isolated", round))
        }
    }
    // The three observed intervals between an unknown and a new warning.
    for (delay in listOf(300L, 500L, 1000L)) {
        add(Step(InspectionCue.UNKNOWN, "probe", offsetMs = delay))
        add(Step(InspectionCue.WARNING, "replacement", offsetMs = delay))
    }
}

internal val shortPlan = buildList {
    val warning = InspectionCue.WARNING
    add(Step(warning, "first"))
    for (round in 1..3) {
        add(Step(warning, "isolated", round, short = round == 2))
        add(Step(warning, "isolated", round, short = round != 2))
    }
    // Each pair changes just the middle phrase. Alternate which variant comes first.
    var group = 0
    fun triple(gap: Long, shortSecond: Boolean, shortThird: Boolean = false) {
        group++
        add(Step(warning, "lead", group, 600))
        add(Step(warning, "second", group, gap, shortSecond))
        add(Step(warning, "third", group, short = shortThird))
    }
    for ((index, gap) in listOf(100L, 300L, 600L, 1000L).withIndex()) {
        triple(gap, index % 2 == 1)
        triple(gap, index % 2 == 0)
    }
    triple(1000, shortSecond = true, shortThird = true)
}

internal enum class Study(val schema: String, val steps: List<Step>) {
    STANDARD("bagdar-speech-v1", plan),
    SHORT("bagdar-speech-short-v1", shortPlan),
}

/** Serial main-thread controller. Requests use their index within this engine instance. */
internal class TimingPlan(
    private val later: (Long, () -> Unit) -> Unit,
    private val issue: (Int, Step) -> Boolean,
    private val end: (String) -> Unit,
    private val steps: List<Step> = plan,
) {
    private var current = -1
    private var waiting = false
    private var closed = false

    fun start() {
        if (current < 0 && !closed) advance()
    }

    private fun advance() {
        if (closed) return
        if (++current == steps.size) return finish("completed")
        val id = current
        val step = steps[id]
        waiting = true
        if (step.timed) {
            // Schedule from request, independent of onStart, onDone and onStop.
            later(step.offsetMs) { if (!closed && current == id) advance() }
        } else {
            later(12_000) { if (!closed && current == id && waiting) finish("timeout") }
        }
        if (!issue(id, step)) finish("rejected")
    }

    fun terminal(id: Int, event: String) {
        if (closed || current < 0 || id != current || !waiting) return
        waiting = false
        if (event == "error") return finish("engine_error")
        if (steps[id].timed && event == "done") return
        if (event != "done") return finish("unexpected_stop")
        val pause = if (steps[id].phase == "third") 3000L else 650L
        later(pause) { if (!closed && current == id) advance() }
    }

    fun finish(status: String) {
        if (closed) return
        closed = true
        end(status)
    }
}
