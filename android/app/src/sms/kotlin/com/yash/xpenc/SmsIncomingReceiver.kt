package com.yash.xpenc

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Telephony
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Bridge compiled only into `XPENC_SMS=on` builds (`src/sms/kotlin`).
 * Invoked reflectively from [MainActivity] so non-SMS builds carry no
 * Telephony or SMS receiver code at all.
 */
object SmsIncomingBridge {
    private const val STREAM = "xpenc/sms/incoming"
    private const val LAUNCH_CHANNEL = "xpenc/sms/launch"
    internal const val EXTRA_SENDER = "com.yash.xpenc.extra.SMS_SENDER"
    internal const val EXTRA_BODY = "com.yash.xpenc.extra.SMS_BODY"
    internal const val EXTRA_DATE = "com.yash.xpenc.extra.SMS_DATE"

    private val main = Handler(Looper.getMainLooper())
    @Volatile
    private var sink: EventChannel.EventSink? = null
    @Volatile
    private var pendingLaunch: Map<String, Any>? = null

    @JvmStatic
    fun attach(messenger: BinaryMessenger) {
        EventChannel(messenger, STREAM).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    sink = events
                }

                override fun onCancel(arguments: Any?) {
                    sink = null
                }
            },
        )
        MethodChannel(messenger, LAUNCH_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "take" -> {
                    val data = pendingLaunch
                    pendingLaunch = null
                    result.success(data)
                }
                else -> result.notImplemented()
            }
        }
    }

    @JvmStatic
    fun takeIntent(intent: Intent?) {
        intent ?: return
        val sender = intent.getStringExtra(EXTRA_SENDER) ?: return
        val body = intent.getStringExtra(EXTRA_BODY) ?: return
        val date = intent.getLongExtra(EXTRA_DATE, System.currentTimeMillis())
        intent.removeExtra(EXTRA_SENDER)
        intent.removeExtra(EXTRA_BODY)
        intent.removeExtra(EXTRA_DATE)

        val payload = mapOf<String, Any>(
            "sender" to sender,
            "body" to body,
            "date" to date,
        )
        val active = sink
        if (active != null) {
            main.post { active.success(payload) }
        } else {
            pendingLaunch = payload
        }
    }

    /** Delivers to the live Flutter UI if listening; returns false otherwise. */
    fun emitIfListening(sender: String, body: String, date: Long): Boolean {
        val active = sink ?: return false
        val payload = mapOf<String, Any>(
            "sender" to sender,
            "body" to body,
            "date" to date,
        )
        main.post { active.success(payload) }
        return true
    }
}

/**
 * Receives real-time bank SMS (only in `XPENC_SMS=on` builds):
 * - If XPENC is open, streams the message straight to Dart to open the
 *   Category + Personal/Work popup immediately.
 * - If XPENC is in the background, posts a high-priority heads-up notification
 *   whose tap opens XPENC straight into that popup.
 *
 * Ignores personal phone numbers, promotional `-P` senders, OTPs, and non-money
 * messages right here so normal texts never trigger a popup or notification.
 */
class SmsIncomingReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val messages = try {
            Telephony.Sms.Intents.getMessagesFromIntent(intent)
        } catch (_: Exception) {
            return
        } ?: return

        val bySender = messages.filterNotNull().groupBy { it.displayOriginatingAddress ?: "" }
        for ((sender, parts) in bySender) {
            val body = parts.joinToString("") { it.messageBody ?: "" }
            if (body.isBlank()) continue
            if (!looksLikeTransactionSms(sender, body)) continue

            val timestamp = parts.firstOrNull()?.timestampMillis ?: System.currentTimeMillis()
            if (SmsIncomingBridge.emitIfListening(sender, body, timestamp)) continue

            showHeadsUpNotification(context, sender, body, timestamp)
        }
    }

    private fun looksLikeTransactionSms(sender: String, body: String): Boolean {
        val upper = sender.trim().uppercase()
        if (upper.isEmpty() || upper.endsWith("-P")) return false
        if (PHONE_NUMBER.matches(upper)) return false
        val lower = body.lowercase()
        if (OTP_RE.containsMatchIn(lower)) return false
        if (DECLINED_RE.containsMatchIn(lower)) return false
        if (!AMOUNT_RE.containsMatchIn(body)) return false
        return DIRECTION_RE.containsMatchIn(lower)
    }

    private fun showHeadsUpNotification(
        context: Context,
        sender: String,
        body: String,
        timestamp: Long,
    ) {
        val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Live bank SMS",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Tap to pick a category and Personal/Work profile for a new bank SMS."
            }
            mgr.createNotificationChannel(channel)
        }

        val tapIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(SmsIncomingBridge.EXTRA_SENDER, sender)
            putExtra(SmsIncomingBridge.EXTRA_BODY, body)
            putExtra(SmsIncomingBridge.EXTRA_DATE, timestamp)
        }
        val notifId = ((timestamp / 1000L) and 0x7FFFFFFF).toInt()
        val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pending = PendingIntent.getActivity(context, notifId, tapIntent, pendingFlags)

        val amount = AMOUNT_RE.find(body)?.value ?: "New transaction"
        val preview = body.replace('\n', ' ').trim().take(120)

        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("$amount • Tap to categorize")
            .setContentText("Pick Category & Personal/Work · $preview")
            .setStyle(NotificationCompat.BigTextStyle().bigText(preview))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setAutoCancel(true)
            .setContentIntent(pending)
            .build()

        try {
            mgr.notify(notifId, notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS not granted yet on Android 13+.
        }
    }

    private companion object {
        const val CHANNEL_ID = "xpenc_sms_live"
        val PHONE_NUMBER = Regex("^\\+?[0-9][0-9 -]{6,}$")
        val OTP_RE = Regex("\\b(otp|one[\\s-]?time[\\s-]?password|verification code|do not share)\\b")
        val DECLINED_RE = Regex("\\b(declined|failed|unsuccessful|not processed|rejected)\\b")
        val AMOUNT_RE = Regex("(?i)(?:rs\\.?|inr|₹)\\s*[0-9][0-9,]*(?:\\.[0-9]{1,2})?")
        val DIRECTION_RE = Regex("\\b(debited|debit|spent|withdrawn|paid|purchase|deducted|sent|credited|credit|received|deposited|refund|reversed)\\b")
    }
}
