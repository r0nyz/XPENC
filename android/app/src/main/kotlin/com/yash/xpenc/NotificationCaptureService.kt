package com.yash.xpenc

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Play-safe, opt-in NotificationListenerService for payment/UPI/bank push
 * notifications (GPay, PhonePe, Paytm, BHIM, CRED, Amazon Pay, and major
 * Indian banks). Needs zero READ_SMS / RECEIVE_SMS permission and never leaves
 * the device. Active only when the user enables XPENC under Android Settings
 * → Notification access.
 */
class NotificationCaptureService : NotificationListenerService() {
    companion object {
        private val ALLOWED_PACKAGES = mapOf(
            "com.google.android.apps.nbu.paisa.user" to "GPay",
            "com.phonepe.app" to "PhonePe",
            "net.one97.paytm" to "Paytm",
            "in.org.npci.upiapp" to "BHIM",
            "com.dreamplug.androidapp" to "CRED",
            "in.amazon.mShop.android.shopping" to "Amazon Pay",
            "com.snapwork.hdfc" to "HDFC",
            "com.csam.icici.bank.imobile" to "ICICI",
            "com.sbi.lotusintouch" to "SBI",
            "com.axis.mobile" to "Axis",
            "com.msf.kbank.mobile" to "Kotak",
            "com.mobikwik_new" to "MobiKwik",
            "com.whatsapp" to "WhatsApp Pay",
        )

        private val MONEY_HINT = Regex(
            "(?:₹|rs\\.?|inr)\\s*\\d",
            RegexOption.IGNORE_CASE,
        )
        private val DIRECTION_HINT = Regex(
            "\\b(paid|sent|received|debited|credited|spent|withdrawn|refund|reversed|payment|transfer)\\b",
            RegexOption.IGNORE_CASE,
        )
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        sbn ?: return
        val pkg = sbn.packageName ?: return
        val appLabel = ALLOWED_PACKAGES[pkg] ?: return

        val extras = sbn.notification?.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.trim().orEmpty()
        val text = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT))
            ?.toString()?.trim().orEmpty()
        val body = listOf(title, text).filter { it.isNotEmpty() }.joinToString(" - ")
        if (body.isEmpty()) return
        if (!MONEY_HINT.containsMatchIn(body) || !DIRECTION_HINT.containsMatchIn(body)) return

        NotificationCaptureBridge.emit(
            sender = appLabel,
            body = body,
            receivedAtMillis = sbn.postTime,
            packageName = pkg,
        )
    }
}

object NotificationCaptureBridge {
    private const val CHANNEL = "money_manager/notifications"
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, CHANNEL)
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "isEnabled" -> result.success(isListenerEnabled(context))
                "openSettings" -> {
                    val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    context.startActivity(intent)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        channel = ch
    }

    fun emit(
        sender: String,
        body: String,
        receivedAtMillis: Long,
        packageName: String,
    ) {
        val payload = mapOf(
            "sender" to sender,
            "body" to body,
            "receivedAtMillis" to receivedAtMillis,
            "packageName" to packageName,
        )
        mainHandler.post {
            channel?.invokeMethod("onNotification", payload)
        }
    }

    private fun isListenerEnabled(context: Context): Boolean {
        val flat = Settings.Secure.getString(
            context.contentResolver,
            "enabled_notification_listeners",
        ) ?: return false
        val target = ComponentName(context, NotificationCaptureService::class.java).flattenToString()
        return flat.split(":").any { it.equals(target, ignoreCase = true) }
    }
}
