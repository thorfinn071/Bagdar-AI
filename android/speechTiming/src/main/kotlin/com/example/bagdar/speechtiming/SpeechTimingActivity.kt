package com.example.bagdar.speechtiming

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.Button
import android.widget.CheckBox
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.util.UUID

class SpeechTimingActivity : Activity() {
    private val names = linkedMapOf("en" to "English", "ru" to "Русский", "kk" to "Қазақша")
    private val choices = mutableMapOf<String, CheckBox>()
    private lateinit var options: LinearLayout
    private lateinit var shortMode: RadioButton
    private lateinit var standardMode: RadioButton
    private lateinit var instructions: TextView
    private val selectedStudy get() = if (shortMode.isChecked) Study.SHORT else Study.STANDARD
    private var study = Study.SHORT
    private lateinit var seated: CheckBox
    private lateinit var start: Button
    private lateinit var stop: Button
    private lateinit var save: Button
    private lateinit var status: TextView
    private lateinit var bar: ProgressBar
    private lateinit var results: TextView
    private val folder get() = File(filesDir, "speech")
    private var latest: File? = null
    private var session: JSONObject? = null
    private var current: SpeechRun? = null
    private val pending = ArrayDeque<String>()
    private var foreground = false
    private var exporting = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        fun dp(n: Int) = (n * resources.displayMetrics.density).toInt()
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(22), dp(18), dp(22), dp(28))
        }
        fun label(value: String, size: Int = 16, parent: LinearLayout = column) = TextView(this).apply {
            text = value
            textSize = size.toFloat()
            setTextColor(Color.rgb(25, 43, 60))
            setPadding(0, dp(6), 0, dp(6))
            parent.addView(this)
        }
        fun check(value: String) = CheckBox(this).apply {
            text = value
            minHeight = dp(48)
            textSize = 17f
            options.addView(this)
        }
        fun button(value: String, action: () -> Unit) = Button(this).apply {
            text = value
            isAllCaps = false
            minHeight = dp(52)
            setOnClickListener { action() }
            column.addView(this)
        }
        label("Bagdar  /  Research", 15)
        label(getString(R.string.title), 28).isAccessibilityHeading = true
        label(getString(R.string.notice))
        options = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            column.addView(this)
        }
        label(getString(R.string.test), 20, options).isAccessibilityHeading = true
        val modes = RadioGroup(this).apply { options.addView(this) }
        fun mode(title: Int) = RadioButton(this).apply {
            id = View.generateViewId()
            setText(title)
            textSize = 17f
            minHeight = dp(48)
            modes.addView(this)
        }
        shortMode = mode(R.string.short_mode)
        standardMode = mode(R.string.standard_mode)
        modes.check(shortMode.id)
        instructions = label("", parent = options)
        label(getString(R.string.languages), 20, options).isAccessibilityHeading = true
        names.forEach { (code, name) ->
            choices[code] = check(name).apply {
                isChecked = true
                setOnCheckedChangeListener { _, _ -> controls() }
            }
        }
        seated = check(getString(R.string.seated)).apply {
            isSaveEnabled = false
            setOnCheckedChangeListener { _, _ -> controls() }
        }
        start = button(getString(R.string.start)) { begin() }
        stop = button(getString(R.string.stop)) { abort() }
        bar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal)
        column.addView(bar)
        status = label("")
        results = label("")
        save = button(getString(R.string.save)) { export() }
        val screen = ScrollView(this).apply {
            setBackgroundColor(Color.WHITE)
            setOnApplyWindowInsetsListener { view, insets ->
                val safe = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
                insets
            }
            addView(column)
        }
        setContentView(screen)
        modes.setOnCheckedChangeListener { _, _ ->
            seated.isChecked = false
            controls()
        }
        val icons = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
            WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
        window.insetsController?.setSystemBarsAppearance(icons, icons)
        latest = folder.listFiles()?.filter { it.extension == "json" }?.maxByOrNull { it.lastModified() }
        latest?.let { file ->
            runCatching {
                val previous = JSONObject(file.readText())
                status.text = getString(R.string.previous, previous.getString("startedUtc"))
                render(previous)
            }.onFailure { status.setText(R.string.read_error) }
        }
        controls()
    }

    private fun controls() {
        val free = session == null && !exporting
        val running = session != null
        options.visibility = if (running) View.GONE else View.VISIBLE
        start.visibility = if (running) View.GONE else View.VISIBLE
        stop.visibility = if (running) View.VISIBLE else View.GONE
        shortMode.isEnabled = free
        standardMode.isEnabled = free
        instructions.text = getString(if (selectedStudy == Study.SHORT) R.string.short_instructions
            else R.string.instructions, selectedStudy.steps.size)
        choices.values.forEach { it.isEnabled = free }
        seated.isEnabled = free
        start.isEnabled = free && seated.isChecked && choices.values.any { it.isChecked }
        stop.isEnabled = session != null
        save.isEnabled = free && latest != null
    }

    private fun begin() {
        if (!foreground || !start.isEnabled) return
        pending.clear()
        pending.addAll(choices.filterValues { it.isChecked }.keys)
        study = selectedStudy
        session = JSONObject().put("schema", study.schema)
            .put("id", UUID.randomUUID().toString()).put("startedUtc", Instant.now().toString())
            .put("model", Build.MANUFACTURER + " " + Build.MODEL).put("api", Build.VERSION.SDK_INT)
            .put("selected", JSONArray(pending.toList())).put("runs", JSONArray())
        bar.max = pending.size * study.steps.size
        bar.progress = 0
        results.text = ""
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        controls()
        next()
    }

    private fun next() {
        val batch = session ?: return
        if (!foreground || pending.isEmpty()) return finishBatch(!foreground)
        val language = pending.removeFirst()
        val finished = batch.getJSONArray("runs")
        status.text = getString(R.string.checking, names[language])
        val runner = SpeechRun(applicationContext, language, study, { index, step ->
            bar.progress = finished.length() * study.steps.size + index + 1
            status.text = if (study == Study.SHORT && step.phase in listOf("lead", "second", "third")) {
                getString(R.string.group_progress, names[language], step.round)
            } else getString(R.string.progress, names[language], index + 1, study.steps.size)
        }) { run ->
            current = null
            finished.put(run)
            render(batch)
            if (run.getString("status") == "aborted") finishBatch(true) else next()
        }
        current = runner
        runner.start()
    }

    private fun render(batch: JSONObject) {
        val runs = batch.getJSONArray("runs")
        val mode = if (batch.optString("schema") == Study.SHORT.schema) R.string.short_mode else R.string.standard_mode
        results.text = (0 until runs.length()).joinToString("\n", prefix = getString(mode) + "\n") { index ->
            val r = runs.getJSONObject(index)
            val name = names[r.getString("language")]
            val state = when (val code = r.getString("status")) {
                "completed" -> getString(R.string.ended)
                "no_offline_voice" -> getString(R.string.missing_voice)
                "timeout", "init_timeout" -> getString(R.string.timeout)
                "aborted" -> getString(R.string.aborted)
                else -> code.replace('_', ' ')
            }
            "$name · $state"
        }
    }

    private fun finishBatch(aborted: Boolean) {
        val batch = session ?: return
        session = null
        pending.clear()
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        batch.put("aborted", aborted)
        latest = runCatching {
            folder.mkdirs()
            val prefix = if (study == Study.SHORT) "speech-short" else "speech"
            val file = File(folder, "$prefix-${batch.getString("id")}.json")
            val tmp = File(folder, file.name + ".tmp")
            tmp.writeText(batch.toString(2))
            check(tmp.renameTo(file))
            file
        }.getOrNull()
        if (!aborted) bar.progress = bar.max
        status.setText(when {
            latest == null -> R.string.write_error
            aborted -> R.string.partial
            else -> R.string.finished
        })
        seated.isChecked = false
        controls()
    }

    private fun abort() {
        current?.stop()
        if (session != null) finishBatch(true)
    }

    @Suppress("DEPRECATION")
    private fun export() {
        val file = latest ?: return
        exporting = true
        controls()
        try {
            startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/json"
                putExtra(Intent.EXTRA_TITLE, file.name)
            }, 101)
        } catch (_: android.content.ActivityNotFoundException) {
            status.setText(R.string.export_error)
            exporting = false
            controls()
        }
    }

    @Deprecated("Platform Activity document picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 101) return
        val uri: Uri? = data?.data
        val file = latest
        if (resultCode == RESULT_OK && uri != null && file != null) {
            Thread {
                val ok = runCatching {
                    checkNotNull(contentResolver.openOutputStream(uri)).use { it.write(file.readBytes()) }
                }.isSuccess
                runOnUiThread {
                    status.setText(if (ok) R.string.exported else R.string.export_error)
                    exporting = false
                    controls()
                }
            }.start()
        } else {
            exporting = false
            controls()
        }
    }

    override fun onResume() {
        super.onResume()
        foreground = true
    }

    override fun onPause() {
        foreground = false
        abort()
        super.onPause()
    }
}
