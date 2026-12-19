package com.example.notch_drop_android

import android.app.Notification
import android.app.RemoteInput
import android.content.Intent
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.util.concurrent.ConcurrentHashMap

class NovaNotificationListener : NotificationListenerService() {

    companion object {
        private data class ReplyAction(
            val action: Notification.Action,
            val remoteInput: RemoteInput
        )

        private val replyActions = ConcurrentHashMap<String, ReplyAction>()
        private val activeCallNotifKeys = ConcurrentHashMap.newKeySet<String>()
        private val otpKeywordRegex =
            Regex("""\b(otp|code|verification|verify|pin|passcode)\b""", RegexOption.IGNORE_CASE)
        private val otpDigitsRegex = Regex("""\b(\d{4,8})\b""")

        fun canReply(notifId: String): Boolean = replyActions.containsKey(notifId)

        fun sendReply(
            context: android.content.Context,
            notifId: String,
            replyText: String
        ): Boolean {
            val target = replyActions[notifId] ?: return false
            return try {
                val intent = Intent()
                val bundle = Bundle()
                bundle.putCharSequence(target.remoteInput.resultKey, replyText)
                RemoteInput.addResultsToIntent(arrayOf(target.remoteInput), intent, bundle)
                target.action.actionIntent.send(context, 0, intent)
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        NovaEventBus.ensureNativeServerStarted(applicationContext)
        NovaKeepAliveService.start(applicationContext)
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val pkg = sbn.packageName ?: return

        // Ignore our own app notifications and ongoing/summary noise
        if (pkg == applicationContext.packageName) return
        val notif = sbn.notification ?: return
        if ((notif.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return

        val extras = notif.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.trim() ?: ""
        val text = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT))?.toString()?.trim() ?: ""

        val notifId = sbn.key ?: "${pkg}_${sbn.id}_${sbn.postTime}"
        val appName = try {
            val pm = applicationContext.packageManager
            val appInfo = pm.getApplicationInfo(pkg, 0)
            pm.getApplicationLabel(appInfo).toString()
        } catch (_: Exception) {
            pkg
        }

        // Detect WhatsApp / Messenger / Telegram / VoIP incoming calls even when FLAG_ONGOING_EVENT is set
        if (notif.category == Notification.CATEGORY_CALL) {
            val hasAnswerAction = notif.actions?.any { act ->
                val t = act.title?.toString()?.lowercase() ?: ""
                t.contains("answer") || t.contains("accept")
            } == true
            val lowerText = text.lowercase()
            val isOngoing = lowerText.contains("ongoing") || lowerText.contains("in progress")
            val isRinging = !isOngoing && (hasAnswerAction ||
                lowerText.contains("incoming") ||
                lowerText.contains("voice call") ||
                lowerText.contains("video call"))

            if (isRinging) {
                activeCallNotifKeys.add(notifId)
                NovaEventBus.emit(
                    applicationContext,
                    mapOf(
                        "type" to "call",
                        "state" to "ringing",
                        "caller" to (if (title.isNotEmpty()) title else appName),
                        "number" to (if (text.isNotEmpty()) "$appName • $text" else appName),
                        "timestamp" to sbn.postTime
                    )
                )
            } else if (activeCallNotifKeys.remove(notifId)) {
                NovaEventBus.emit(
                    applicationContext,
                    mapOf(
                        "type" to "call",
                        "state" to "offhook",
                        "timestamp" to System.currentTimeMillis()
                    )
                )
            }
            return
        }

        if ((notif.flags and Notification.FLAG_ONGOING_EVENT) != 0) return
        if (title.isEmpty() && text.isEmpty()) return

        // Cache RemoteInput action if app (e.g. WhatsApp/Messenger/Telegram/SMS) supports direct reply
        var supportsReply = false
        notif.actions?.forEach { action ->
            val inputs = action.remoteInputs
            if (inputs != null && inputs.isNotEmpty() && action.actionIntent != null) {
                replyActions[notifId] = ReplyAction(action, inputs[0])
                supportsReply = true
                return@forEach
            }
        }
        if (replyActions.size > 40) {
            replyActions.clear()
        }

        // Detect OTP codes in SMS / Bank / Verification notifications
        val combined = "$title $text"
        var otpCode: String? = null
        if (otpKeywordRegex.containsMatchIn(combined)) {
            otpCode = otpDigitsRegex.find(combined)?.groupValues?.getOrNull(1)
        }

        NovaEventBus.emit(
            applicationContext,
            mapOf(
                "type" to "notification",
                "notifId" to notifId,
                "packageName" to pkg,
                "appName" to appName,
                "title" to title,
                "text" to text,
                "canReply" to supportsReply,
                "otp" to otpCode,
                "timestamp" to sbn.postTime
            )
        )
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val key = sbn?.key ?: return
        replyActions.remove(key)
        if (activeCallNotifKeys.remove(key)) {
            NovaEventBus.emit(
                applicationContext,
                mapOf(
                    "type" to "call",
                    "state" to "idle",
                    "timestamp" to System.currentTimeMillis()
                )
            )
        }
    }
}
