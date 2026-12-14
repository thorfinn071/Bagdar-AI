package com.example.bagdar.capture

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import java.util.Locale

/** Only the explicitly started stationary voice test owns this engine. */
internal class SideCheckVoice(context: Context, private val onFailure: () -> Unit) {
    private val ui = Handler(Looper.getMainLooper())
    private val sequence = SideCheckSequence()
    private var ready = false
    private var closed = false
    private var playing: InspectionCue? = null
    private var request = 0
    private var requestedNs = 0L
    private var language = Locale.getDefault().language
    private val engine = TextToSpeech(context.applicationContext) { result ->
        ui.post { initialize(result) }
    }

    private val progress = object : UtteranceProgressListener() {
        override fun onStart(id: String) {
            Log.i(LiveRgbdInspection.TAG, "stationary_test start=$id elapsedNs=${SystemClock.elapsedRealtimeNanos()}")
        }
        override fun onDone(id: String) = complete(id, true)
        @Suppress("OVERRIDE_DEPRECATION")
        override fun onError(id: String) = complete(id, false)
        override fun onError(id: String, errorCode: Int) = complete(id, false)
        override fun onStop(id: String, interrupted: Boolean) = complete(id, false)
    }

    private fun complete(id: String, success: Boolean) {
        ui.post {
            if (!closed && playing != null && id == request.toString()) {
                if (success) {
                    sequence.finished()
                    playing = null
                } else fail()
            }
        }
    }

    private val timeout = Runnable { if (!ready && !closed) fail() }

    init {
        ui.postDelayed(timeout, 5000L)
    }

    private fun initialize(result: Int) {
        if (closed) return
        if (result != TextToSpeech.SUCCESS) return fail()
        val preferred = when (language) {
            "kk" -> listOf("kk", "ru", "en")
            "ru" -> listOf("ru", "en")
            else -> listOf("en", "ru")
        }
        val voices = engine.voices.orEmpty().filter {
            !it.isNetworkConnectionRequired &&
                TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in it.features.orEmpty()
        }
        val voice = preferred.firstNotNullOfOrNull { lang ->
            voices.firstOrNull { it.locale.language == lang }
        } ?: return fail()
        if (engine.setVoice(voice) != TextToSpeech.SUCCESS ||
            engine.setOnUtteranceProgressListener(progress) != TextToSpeech.SUCCESS
        ) return fail()
        language = voice.locale.language
        ready = true
    }

    fun update(reading: LiveDepthReading?, nowNs: Long): String? {
        if (closed || !ready) return null
        if (playing != null && nowNs - requestedNs > 5_000_000_000L) {
            fail()
            return null
        }
        val cue = sequence.update(reading, nowNs)
        if (cue == playing) return cue?.let { phrase(it, language) }
        request++
        playing = cue
        if (cue == null) {
            engine.stop()
            return null
        }
        val text = phrase(cue, language)
        requestedNs = SystemClock.elapsedRealtimeNanos()
        Log.i(LiveRgbdInspection.TAG, "stationary_test id=$request cue=$cue sourceNs=${reading?.sourceNs} " +
            "requestedNs=$requestedNs")
        if (engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, request.toString()) != TextToSpeech.SUCCESS) {
            fail()
            return null
        }
        return text
    }

    private fun fail() {
        close()
        onFailure()
    }

    fun close() {
        if (closed) return
        closed = true
        ui.removeCallbacks(timeout)
        engine.stop()
        engine.shutdown()
    }

    companion object {
        fun phrase(cue: InspectionCue, language: String): String = when (cue) {
            InspectionCue.WARNING -> when (language) {
                "ru" -> "Стоп. Впереди препятствие."
                "kk" -> "Тоқтаңыз. Алда кедергі бар."
                else -> "Stop. Obstacle ahead."
            }
            InspectionCue.CHECK_LEFT -> when (language) {
                "ru" -> "Не сходя с места, проверьте тростью слева."
                "kk" -> "Орныңыздан қозғалмай, сол жақты таяқпен тексеріңіз."
                else -> "Stay still. Check the left side with your cane."
            }
            InspectionCue.CHECK_RIGHT -> when (language) {
                "ru" -> "Не сходя с места, проверьте тростью справа."
                "kk" -> "Орныңыздан қозғалмай, оң жақты таяқпен тексеріңіз."
                else -> "Stay still. Check the right side with your cane."
            }
            InspectionCue.UNKNOWN -> when (language) {
                "ru" -> "Не удалось определить сторону."
                "kk" -> "Қай жақты тексеру керегін анықтай алмадым."
                else -> "I can't tell which side to check."
            }
        }
    }
}
