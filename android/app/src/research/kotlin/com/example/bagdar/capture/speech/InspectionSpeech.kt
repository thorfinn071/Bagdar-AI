package com.example.bagdar.capture

import android.speech.tts.TextToSpeech
import android.speech.tts.Voice

internal enum class InspectionCue { WARNING, CHECK_LEFT, CHECK_RIGHT, UNKNOWN }

/** Shared by the stationary Research test and the standalone timing APK. */
internal object InspectionSpeech {
    /** Test candidate shared by desktop replay and the stationary timing app only. */
    fun shortWarning(language: String): String {
        require(language in setOf("en", "ru", "kk"))
        val full = phrase(InspectionCue.WARNING, language)
        require(". " in full)
        return full.substringBefore(". ") + "."
    }

    fun installedOffline(voice: Voice): Boolean =
        !voice.isNetworkConnectionRequired &&
            TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in voice.features.orEmpty()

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
