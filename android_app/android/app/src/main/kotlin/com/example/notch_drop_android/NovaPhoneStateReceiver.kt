package com.example.notch_drop_android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.ContactsContract
import android.telephony.TelephonyManager

class NovaPhoneStateReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val state = intent.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return

        @Suppress("DEPRECATION")
        val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)

        if (state == TelephonyManager.EXTRA_STATE_RINGING) {
            val display = if (!number.isNullOrBlank()) {
                resolveContactName(context, number) ?: number
            } else {
                "Incoming Call"
            }
            NovaEventBus.emit(
                context.applicationContext,
                mapOf(
                    "type" to "call",
                    "state" to "ringing",
                    "caller" to display,
                    "number" to (number ?: ""),
                    "timestamp" to System.currentTimeMillis()
                )
            )
        } else if (state == TelephonyManager.EXTRA_STATE_IDLE ||
            state == TelephonyManager.EXTRA_STATE_OFFHOOK
        ) {
            NovaEventBus.emit(
                context.applicationContext,
                mapOf(
                    "type" to "call",
                    "state" to state.lowercase(),
                    "caller" to "",
                    "number" to "",
                    "timestamp" to System.currentTimeMillis()
                )
            )
        }
    }

    private fun resolveContactName(context: Context, phoneNumber: String): String? {
        return try {
            val uri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                Uri.encode(phoneNumber)
            )
            context.contentResolver.query(
                uri,
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }
}
