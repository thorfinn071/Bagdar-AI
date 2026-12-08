package com.example.bagdar

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Presents a cancellation action while the Flutter engine owns an active fall countdown. */
internal class FallCountdownNotification(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "bagdar/fall_countdown")
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val cancelAction = "${context.packageName}.FALL_COUNTDOWN_CANCEL"
    private var incident: Long? = null
    private var actionVersion = -1
    private var actionExpiresAt = 0L

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val id = intent.getLongExtra("incident", -1L)
            val version = intent.getIntExtra("actionVersion", -1)
            if (intent.action != cancelAction || id != incident || version != actionVersion ||
                SystemClock.elapsedRealtime() >= actionExpiresAt
            ) return
            // Consume this stage before handing it to Flutter. A second press
            // needs the newly published confirmation action for this incident.
            actionVersion = -1
            channel.invokeMethod("cancelAction", mapOf("incident" to id, "actionVersion" to version))
        }
    }

    init {
        ContextCompat.registerReceiver(context, receiver, IntentFilter(cancelAction), ContextCompat.RECEIVER_NOT_EXPORTED)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(canPost())
                "show" -> {
                    try {
                        show(call)
                        result.success(null)
                    } catch (error: SecurityException) {
                        result.error("NOTIFICATION_UNAVAILABLE", error.message, null)
                    }
                }
                "clear" -> {
                    if (call.argument<Number>("incident")?.toLong() == incident) clear()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun show(call: MethodCall) {
        val id = call.argument<Number>("incident")?.toLong() ?: return
        val version = call.argument<Int>("actionVersion") ?: return
        val remaining = call.argument<Number>("remainingMs")?.toLong() ?: return
        val confirmation = call.argument<Number>("confirmationMs")?.toLong()
        if (remaining <= 0 || (confirmation != null && confirmation <= 0) ||
            !canPost()
        ) return
        val name = call.argument<String>("title") ?: return
        val body = call.argument<String>("body") ?: return
        val actionLabel = call.argument<String>("actionLabel") ?: return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "Bagdar SOS", NotificationManager.IMPORTANCE_HIGH).apply {
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
        )

        val cancel = Intent(cancelAction).setPackage(context.packageName)
            .setData(Uri.parse("bagdar-fall://cancel/$id/$version"))
            .putExtra("incident", id)
            .putExtra("actionVersion", version)
        val pendingCancel = PendingIntent.getBroadcast(
            context, 0, cancel, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val cancelButton = Notification.Action.Builder(
            android.graphics.drawable.Icon.createWithResource(context, android.R.drawable.ic_menu_close_clear_cancel),
            actionLabel, pendingCancel,
        ).apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) setAuthenticationRequired(false)
        }.build()
        val openApp = context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            PendingIntent.getActivity(context, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val notification = Notification.Builder(context, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle(name)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(openApp)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_ALARM)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setWhen(System.currentTimeMillis() + remaining)
            .setUsesChronometer(true)
            .setChronometerCountDown(true)
            .setTimeoutAfter(remaining)
            .addAction(cancelButton)
            .build()
        incident = id
        actionVersion = version
        actionExpiresAt = SystemClock.elapsedRealtime() + minOf(remaining, confirmation ?: remaining)
        manager.notify(NOTIFICATION_ID, notification)
    }

    private fun canPost(): Boolean = manager.areNotificationsEnabled() &&
        manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE

    private fun clear() {
        incident = null
        actionVersion = -1
        manager.cancel(NOTIFICATION_ID)
    }

    fun dispose() {
        clear()
        channel.setMethodCallHandler(null)
        context.unregisterReceiver(receiver)
    }

    private companion object {
        const val CHANNEL = "bagdar_fall_countdown"
        const val NOTIFICATION_ID = 11201
    }
}
