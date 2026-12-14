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
import android.view.WindowInsets
import android.view.WindowInsetsController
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
    private lateinit var startVoice: Button
    private lateinit var testSignal: Button
    private var voice: SideCheckVoice? = null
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
            val spoken = voice?.update(reading, now)
            val message = spoken ?: when (result?.state) {
                LaneState.OBSTACLE -> "Стенд видит препятствие впереди."
                LaneState.NO_OBSERVATION -> if (reading.inspection != null) "Впереди низкое препятствие."
                    else "Стенд пока не видит препятствия. Безопасность прохода неизвестна."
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
            ui.postDelayed(this, if (voice == null) 100L else 50L)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val layout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val padding = (20 * resources.displayMetrics.density).toInt()
            setPadding(padding, padding, padding, padding)
        }
        layout.addView(TextView(this).apply {
            text = "Bagdar Research"
            textSize = 22f
            setTextColor(android.graphics.Color.BLACK)
            setPadding(0, 0, 0, (8 * resources.displayMetrics.density).toInt())
            isAccessibilityHeading = true
        })
        status = TextView(this).apply {
            text = "Стойте на месте. Снимайте согласованную сцену без посторонних. " +
                "Голосовой тест подсказывает, какую сторону проверить, оставаясь на месте."
            minLines = 4
            setTextColor(android.graphics.Color.DKGRAY)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        consent = CheckBox(this).apply {
            text = "Я стою на месте. Сохранить сцену на телефоне разрешаю только при выборе записи."
            minimumHeight = (48 * resources.displayMetrics.density).toInt()
        }
        start = Button(this).apply {
            text = "Начать запись до 10 секунд"
            setOnClickListener { startCapture() }
        }
        startLive = Button(this).apply {
            text = "Проверить глубину в реальном времени"
            setOnClickListener { startInspection() }
        }
        startVoice = Button(this).apply {
            text = "Голосовой тест на месте. Препятствие впереди и проверка сторон"
            setOnClickListener { startInspection(withVoice = true) }
        }
        stop = Button(this).apply {
            text = "Остановить"
            isEnabled = false
            setOnClickListener {
                recorder?.stop("user_stop")
                stopVoice()
                live?.stop()
                disarmSignal()
                armSignal.isEnabled = false
                ui.removeCallbacks(updateLiveStatus)
                stop.isEnabled = false
            }
        }
        testSignal = Button(this).apply {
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
        for (control in listOf(start, startLive, startVoice, stop, testSignal, armSignal)) {
            control.isAllCaps = false
            layout.addView(control)
        }
        layout.addView(benchStatus)
        setContentView(ScrollView(this).apply {
            setOnApplyWindowInsetsListener { view, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
            addView(layout)
        })
        val icons = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
            WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
        window.insetsController?.setSystemBarsAppearance(icons, icons)
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
    }

    private fun claimCamera(control: Button): Boolean {
        if (!activityResumed || recorder != null || live != null) return false
        if (!consent.isChecked) {
            status.text = "Подтвердите, что стоите на месте."
            return false
        }
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), 71)
            status.text = "После разрешения камеры снова нажмите «${control.text}»."
            return false
        }
        try {
            if (ArCoreApk.getInstance().requestInstall(this, true) == ArCoreApk.InstallStatus.INSTALL_REQUESTED) {
                status.text = "После установки ARCore снова нажмите «${control.text}»."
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
        startVoice.isEnabled = false
        consent.isEnabled = false
        stop.isEnabled = true
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        return true
    }

    private fun startCapture() {
        if (!claimCamera(start)) return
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

    private fun startInspection(withVoice: Boolean = false) {
        if (!claimCamera(if (withVoice) startVoice else startLive)) return
        status.text = "Запускается камера. Стойте на месте."
        if (withVoice) {
            // The test owns speech. Avoid reading every camera update over it.
            status.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_NONE
            testSignal.isEnabled = false
            benchStatus.text = "Стойте на месте. Сторона для проверки тростью не означает, что можно идти."
            voice = SideCheckVoice(this) {
                stopVoice()
                testSignal.isEnabled = true
                benchStatus.text = "Голосовой тест недоступен. Проверьте установленные офлайн-голоса."
            }
        }
        val next = LiveRgbdInspection(applicationContext, inspectSides = withVoice) { reason ->
            runOnUiThread {
                stopVoice()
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
        armSignal.isEnabled = !withVoice
        ui.post(updateLiveStatus)
    }

    private fun stopVoice() {
        if (voice == null) return
        voice?.close()
        voice = null
        benchStatus.text = ""
        status.text = ""
        status.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
    }

    private fun releaseCameraControls(message: String) {
        captureLease.set(false)
        if (isDestroyed) return
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        disarmSignal()
        status.text = message
        start.isEnabled = true
        startLive.isEnabled = true
        startVoice.isEnabled = true
        testSignal.isEnabled = true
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
        stopVoice()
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
        stopVoice()
        recorder?.stop("activity_destroyed")
        live?.stop()
        super.onDestroy()
    }

    companion object {
        // Holds across Activity recreation until the old worker has closed Session/GL.
        private val captureLease = AtomicBoolean(false)
    }
}
