package com.example.bagdar.speechtiming

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.example.bagdar.capture.InspectionSpeech
import org.json.JSONArray
import org.json.JSONObject

/** One explicitly selected language, one engine, and no language fallback. */
internal class SpeechRun(
    private val context: Context,
    private val language: String,
    private val study: Study,
    private val progress: (Int, Step) -> Unit,
    private val complete: (JSONObject) -> Unit,
) {
    private val ui = Handler(Looper.getMainLooper())
    private val events = JSONArray()
    private val report = JSONObject().put("language", language).put("events", events)
    private var engine: TextToSpeech? = null
    private var closed = false
    private var ready = false
    private val control = TimingPlan(
        later = { ms, job -> ui.postDelayed({ job() }, ms) },
        issue = ::issue,
        end = ::close,
        steps = study.steps,
    )

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(id: String) = receive(id, "start")
        override fun onDone(id: String) = receive(id, "done")
        override fun onStop(id: String, interrupted: Boolean) =
            receive(id, if (interrupted) "stopped" else "flushed")
        @Suppress("OVERRIDE_DEPRECATION")
        override fun onError(id: String) = receive(id, "error")
        override fun onError(id: String, errorCode: Int) = receive(id, "error", errorCode)
    }

    private fun receive(id: String, event: String, error: Int? = null) {
        // Capture callback time on its originating thread, before UI dispatch.
        val ns = SystemClock.elapsedRealtimeNanos()
        ui.post {
            if (closed) return@post
            val index = id.toIntOrNull() ?: return@post
            val item = JSONObject().put("id", index).put("event", event).put("ns", ns)
            if (error != null) item.put("errorCode", error)
            events.put(item)
            // Keep late callbacks from a previous phrase for scoring only.
            if (event != "start") control.terminal(index, event)
        }
    }

    fun start() {
        report.put("initRequestNs", SystemClock.elapsedRealtimeNanos())
        ui.postDelayed({ if (!ready) control.finish("init_timeout") }, 10_000)
        try {
            engine = TextToSpeech(context.applicationContext) { result ->
                val ns = SystemClock.elapsedRealtimeNanos()
                ui.post {
                    if (!closed) {
                        report.put("initCallbackNs", ns)
                        try {
                            initialize(result)
                        } catch (_: RuntimeException) {
                            control.finish("engine_error")
                        }
                    }
                }
            }
        } catch (_: RuntimeException) {
            control.finish("init_error")
        }
    }

    private fun initialize(result: Int) {
        val tts = engine ?: return control.finish("init_error")
        if (result != TextToSpeech.SUCCESS) return control.finish("init_error")
        report.put("defaultEngine", tts.defaultEngine ?: "unknown")
        val voice = tts.voices.orEmpty().firstOrNull {
            it.locale.language == language && InspectionSpeech.installedOffline(it)
        } ?: return control.finish("no_offline_voice")
        report.put("requestedVoice", voice.name)
        if (tts.setVoice(voice) != TextToSpeech.SUCCESS) return control.finish("voice_error")
        val selected = tts.voice ?: return control.finish("voice_unconfirmed")
        report.put("voice", selected.name).put("locale", selected.locale.toLanguageTag())
        if (selected.name != voice.name || selected.locale.language != language ||
            !InspectionSpeech.installedOffline(selected)
        ) return control.finish("voice_mismatch")
        if (tts.setOnUtteranceProgressListener(listener) != TextToSpeech.SUCCESS) {
            return control.finish("listener_error")
        }
        ready = true
        report.put("readyNs", SystemClock.elapsedRealtimeNanos())
        control.start()
    }

    private fun issue(id: Int, step: Step): Boolean {
        val tts = engine ?: return false
        val phrase = step.phrase(language)
        val item = JSONObject().put("event", "request").put("id", id).put("cue", step.code)
            .put("phase", step.phase).put("round", step.round).put("offsetMs", step.offsetMs)
        if (study == Study.SHORT) item.put("phrase", phrase)
        val ns = SystemClock.elapsedRealtimeNanos()
        val accepted = try {
            tts.speak(phrase, TextToSpeech.QUEUE_FLUSH, null, id.toString()) == TextToSpeech.SUCCESS
        } catch (_: RuntimeException) {
            false
        }
        val returned = SystemClock.elapsedRealtimeNanos()
        events.put(item.put("ns", ns).put("returnedNs", returned).put("accepted", accepted))
        progress(id, step)
        return accepted
    }

    fun stop() = control.finish("aborted")

    private fun close(status: String) {
        if (closed) return
        closed = true
        ui.removeCallbacksAndMessages(null)
        report.put("status", status).put("endNs", SystemClock.elapsedRealtimeNanos())
        engine?.let {
            runCatching { it.stop() }
            runCatching { it.shutdown() }
        }
        engine = null
        complete(report)
    }
}
