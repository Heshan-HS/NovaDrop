package com.example.notch_drop_android

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.MediaScannerConnection
import android.os.BatteryManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var lastBatteryLevel = -1
    private var lastCharging = false

    private val batteryReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
            val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
            val isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                status == BatteryManager.BATTERY_STATUS_FULL
            val pct = if (level >= 0 && scale > 0) (level * 100) / scale else return

            if (pct != lastBatteryLevel || isCharging != lastCharging) {
                lastBatteryLevel = pct
                lastCharging = isCharging
                NovaEventBus.emit(
                    applicationContext,
                    mapOf(
                        "type" to "battery",
                        "level" to pct,
                        "charging" to isCharging
                    )
                )
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        registerReceiver(batteryReceiver, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        NovaEventBus.ensureNativeServerStarted(applicationContext)
        NovaKeepAliveService.start(applicationContext)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "notchdrop/events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    NovaEventBus.eventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    NovaEventBus.eventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "notchdrop/media")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scanFile" -> {
                        val path = call.argument<String>("path")
                        if (path != null) {
                            MediaScannerConnection.scanFile(
                                applicationContext,
                                arrayOf(path),
                                null,
                                null
                            )
                        }
                        result.success(true)
                    }
                    "isNotificationAccessEnabled" -> {
                        result.success(isNotificationServiceEnabled())
                    }
                    "openNotificationAccessSettings" -> {
                        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                        result.success(true)
                    }
                    "openAppSettings" -> {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            android.net.Uri.fromParts("package", packageName, null)
                        )
                        startActivity(intent)
                        result.success(true)
                    }
                    "replyToNotification" -> {
                        val notifId = call.argument<String>("notifId") ?: ""
                        val text = call.argument<String>("text") ?: ""
                        val ok = NovaNotificationListener.sendReply(
                            applicationContext,
                            notifId,
                            text
                        )
                        result.success(ok)
                    }
                    "saveLaptopTarget" -> {
                        val ip = call.argument<String>("laptopIp") ?: ""
                        val devId = call.argument<String>("deviceId") ?: ""
                        val devName = call.argument<String>("deviceName") ?: ""
                        if (ip.isNotEmpty()) {
                            NovaEventBus.saveTarget(
                                applicationContext,
                                ip,
                                devId,
                                devName
                            )
                        }
                        result.success(true)
                    }
                    "getEventsSince" -> {
                        val since = (call.argument<Number>("since")?.toLong()) ?: 0L
                        result.success(NovaEventBus.getEventsSince(since))
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun isNotificationServiceEnabled(): Boolean {
        val cn = ComponentName(this, NovaNotificationListener::class.java)
        val flat = Settings.Secure.getString(contentResolver, "enabled_notification_listeners")
        return flat != null && flat.contains(cn.flattenToString())
    }

    override fun onResume() {
        super.onResume()
        NovaEventBus.isUiInForeground = true
    }

    override fun onPause() {
        NovaEventBus.isUiInForeground = false
        super.onPause()
    }

    override fun onDestroy() {
        try {
            unregisterReceiver(batteryReceiver)
        } catch (_: Exception) {}
        super.onDestroy()
    }
}
