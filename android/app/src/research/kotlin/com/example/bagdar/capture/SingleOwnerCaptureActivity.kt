package com.example.bagdar.capture

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.CheckBox
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.google.ar.core.ArCoreApk
import java.util.concurrent.atomic.AtomicBoolean

/** Native Research entry for local recording and a stationary live diagnostic. */
class SingleOwnerCaptureActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var consent: CheckBox
    private lateinit var start: Button
    private lateinit var startLive: Button
    private lateinit var stop: Button
    private lateinit var armSignal: Button
    private lateinit var benchStatus: TextView
    private var recorder: SingleOwnerCaptureRecorder? = null
    private var live: LiveRgbdInspection? = null
    private var activityResumed = false
    private val ui = Handler(Looper.getMainLooper())
    private var tone: ToneGenerator? = null
    private var vibrator: Vibrator? = null
    private var armedAtNs: Long? = null

    private val updateLiveStatus = object : Runnable {
        override fun run() {
            if (!activityResumed || live == null) return
            val now = SystemClock.elapsedRealtimeNanos()
            val reading = live?.reading(now)
            val result = reading?.observation
            val message = when (result?.state) {
                LaneState.OBSTACLE -> "Стенд видит препятствие впереди."
                LaneState.NO_OBSERVATION -> "Стенд пока не видит препятствия. Безопасность прохода неизвестна."
                LaneState.UNAVAILABLE, null -> "Свежая глубина недоступна."
            }
            if (status.text.toString() != message) status.text = message
            armedAtNs?.let { armed ->
                when {
                    now - armed >= 5_000_000_000L -> {
                        disarmSignal()
                        benchStatus.text = "Время теста истекло. Новый сигнал не отправлен."
                    }
                    reading != null && reading.receivedNs >= armed && result?.state == LaneState.OBSTACLE -> {
                        if (playTestSignal(reading)) disarmSignal()
                    }
                }
            }
            ui.postDelayed(this, 100)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val padding = (20 * resources.displayMetrics.density).toInt()
            setPadding(padding, padding, padding, padding)
        }
        status = TextView(this).apply {
            text = "Bagdar Research. Стойте на месте. Снимайте согласованную сцену без посторонних. " +
                "Живой стенд показывает результат на экране. Подсказки движения отключены."
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        consent = CheckBox(this).apply {
            text = "Я стою на месте. При запуске записи согласен сохранить эту сцену локально."
        }
        start = Button(this).apply {
            text = "Начать запись до 10 секунд"
            setOnClickListener { startCapture() }
        }
        startLive = Button(this).apply {
            text = "Проверить глубину в реальном времени"
            setOnClickListener { startInspection() }
        }
        stop = Button(this).apply {
            text = "Остановить"
            isEnabled = false
            setOnClickListener {
                recorder?.stop("user_stop")
                live?.stop()
                disarmSignal()
                armSignal.isEnabled = false
                ui.removeCallbacks(updateLiveStatus)
                stop.isEnabled = false
            }
        }
        val testSignal = Button(this).apply {
            text = "Ручной тест звука и вибрации"
            setOnClickListener { playTestSignal() }
        }
        armSignal = Button(this).apply {
            text = "Проверить сигнал по следующему препятствию"
            isEnabled = false
            setOnClickListener {
                if (!activityResumed || live == null) return@setOnClickListener
                armedAtNs = SystemClock.elapsedRealtimeNanos()
                isEnabled = false
                benchStatus.text = "Стойте на месте. Тест ждёт новый результат до пяти секунд."
            }
        }
        benchStatus = TextView(this).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        layout.addView(status)
        layout.addView(consent)
        layout.addView(start)
        layout.addView(startLive)
        layout.addView(stop)
        layout.addView(testSignal)
        layout.addView(armSignal)
        layout.addView(benchStatus)
        setContentView(ScrollView(this).apply { addView(layout) })
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
    }

    private fun claimCamera(): Boolean {
        if (!activityResumed || recorder != null || live != null) return false
        if (!consent.isChecked) {
            status.text = "Подтвердите, что стоите на месте."
            return false
        }
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), 71)
            status.text = "После разрешения камеры нажмите «Начать» ещё раз."
            return false
        }
        try {
            if (ArCoreApk.getInstance().requestInstall(this, true) == ArCoreApk.InstallStatus.INSTALL_REQUESTED) {
                status.text = "После установки ARCore нажмите «Начать» ещё раз."
                return false
            }
        } catch (error: Exception) {
            status.text = "ARCore недоступен: ${error.javaClass.simpleName}"
            return false
        }
        if (!captureLease.compareAndSet(false, true)) {
            status.text = "Предыдущая проверка ещё освобождает камеру. Дождитесь завершения."
            return false
        }
        start.isEnabled = false
        startLive.isEnabled = false
        consent.isEnabled = false
        stop.isEnabled = true
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        return true
    }

    private fun startCapture() {
        if (!claimCamera()) return
        val next = SingleOwnerCaptureRecorder(this) { message, finished ->
            runOnUiThread {
                if (finished) {
                    recorder = null
                    releaseCameraControls(message)
                } else if (!isDestroyed && activityResumed) {
                    status.text = message
                }
            }
        }
        recorder = next
        next.start()
    }

    private fun startInspection() {
        if (!claimCamera()) return
        status.text = "Запускается камера. Стойте на месте."
        val next = LiveRgbdInspection(applicationContext) { reason ->
            runOnUiThread {
                live = null
                ui.removeCallbacks(updateLiveStatus)
                val message = when (reason) {
                    "stopped" -> "Проверка глубины остановлена."
                    "raw_depth_unsupported" -> "Этот телефон не поддерживает нужный режим глубины ARCore."
                    else -> "Глубина недоступна. Причина записана в журнал проверки."
                }
                releaseCameraControls(message)
            }
        }
        live = next
        next.start()
        armSignal.isEnabled = true
        ui.post(updateLiveStatus)
    }

    private fun releaseCameraControls(message: String) {
        captureLease.set(false)
        if (isDestroyed) return
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        disarmSignal()
        status.text = message
        start.isEnabled = true
        startLive.isEnabled = true
        consent.isEnabled = true
        consent.isChecked = false
        stop.isEnabled = false
    }

    private fun disarmSignal() {
        armedAtNs = null
        armSignal.isEnabled = activityResumed && live != null
    }

    private fun playTestSignal(reading: LiveDepthReading? = null): Boolean {
        if (!activityResumed) return false
        val requested = SystemClock.elapsedRealtimeNanos()
        if (reading != null && live?.reading(requested) !== reading) return false
        val activeVibrator = if (Build.VERSION.SDK_INT >= 31) {
            getSystemService(VibratorManager::class.java)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Vibrator::class.java)
        }
        vibrator = activeVibrator
        val vibrationRequested = runCatching {
            if (activeVibrator?.hasVibrator() != true) false else {
                activeVibrator.vibrate(VibrationEffect.createOneShot(160, VibrationEffect.DEFAULT_AMPLITUDE))
                true
            }
        }.getOrDefault(false)
        val vibrationDone = SystemClock.elapsedRealtimeNanos()
        val toneRequested = runCatching {
            val generator = tone ?: ToneGenerator(AudioManager.STREAM_MUSIC, 60).also { tone = it }
            generator.startTone(ToneGenerator.TONE_PROP_BEEP, 160)
        }.getOrDefault(false)
        val input = if (reading == null) "manual_feedback" else "bench_feedback sourceNs=${reading.sourceNs} " +
            "receivedElapsedNs=${reading.receivedNs} decidedElapsedNs=${reading.decidedNs}"
        Log.i(LiveRgbdInspection.TAG, "$input requestedElapsedNs=$requested " +
            "vibrationRequestReturnedElapsedNs=$vibrationDone " +
            "toneRequestReturnedElapsedNs=${SystemClock.elapsedRealtimeNanos()} " +
            "vibrationRequested=$vibrationRequested toneRequested=$toneRequested")
        benchStatus.text = if (toneRequested || vibrationRequested) {
            "Тестовый сигнал отправлен. Проверьте звук и вибрацию."
        } else "Тестовый сигнал недоступен."
        return true
    }

    override fun onPause() {
        activityResumed = false
        ui.removeCallbacks(updateLiveStatus)
        disarmSignal()
        benchStatus.text = ""
        live?.stop()
        tone?.release()
        tone = null
        vibrator?.cancel()
        vibrator = null
        recorder?.stop("activity_background")
        super.onPause()
    }

    override fun onDestroy() {
        recorder?.stop("activity_destroyed")
        live?.stop()
        super.onDestroy()
    }

    companion object {
        // Holds across Activity recreation until the old worker has closed Session/GL.
        private val captureLease = AtomicBoolean(false)
    }
}
