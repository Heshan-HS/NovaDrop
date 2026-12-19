package com.example.notch_drop_android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * Native foreground keep-alive service ensuring Nova Drop's :48903 event server
 * and NotificationListenerService are never frozen by OEM app-freezers (e.g. Infinix/Transsion Usf_Hiber).
 */
class NovaKeepAliveService : Service() {

    companion object {
        private const val TAG = "NovaDropNative"
        private const val CHANNEL_ID = "notchdrop_native_keepalive"
        private const val NOTIF_ID = 48903

        fun start(context: Context) {
            val intent = Intent(context, NovaKeepAliveService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Failed to start NovaKeepAliveService: ${e.message}")
            }
        }
    }

    private var wifiLock: WifiManager.WifiLock? = null
    private var silentTrack: AudioTrack? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureForeground()
        NovaEventBus.ensureNativeServerStarted(applicationContext)
        acquireWifiLock()
        startSilentAudioKeepAliveIfOemFreezer()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureForeground()
        NovaEventBus.ensureNativeServerStarted(applicationContext)
        return START_STICKY
    }

    override fun onDestroy() {
        try {
            silentTrack?.stop()
            silentTrack?.release()
        } catch (_: Exception) {}
        silentTrack = null
        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {}
        wifiLock = null
        super.onDestroy()
    }

    private fun ensureForeground() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "Nova Drop Background Bridge",
                    NotificationManager.IMPORTANCE_MIN
                ).apply {
                    description = "Keeps PC Notch alerts and file sync active"
                    setShowBadge(false)
                }
                nm.createNotificationChannel(ch)
            }
        }

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val pendingIntent = if (launchIntent != null) {
            PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        } else null

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val notif = builder
            .setContentTitle("Nova Drop Active")
            .setContentText("Syncing notifications & files with your PC")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .apply { if (pendingIntent != null) setContentIntent(pendingIntent) }
            .build()

        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(
                NOTIF_ID,
                notif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun acquireWifiLock() {
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            @Suppress("DEPRECATION")
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm.createWifiLock(mode, "NovaDrop:KeepAlive").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Exception) {}
    }

    /**
     * Transsion XOS (Infinix / Tecno / itel) Usf_Hiber freezes background UIDs and
     * destroys their sockets even when Battery is Unrestricted, unless AudioMix is active.
     * A 0-volume static loop (zero AudioFocus requested) keeps the bridge alive with ~0% CPU.
     */
    private fun startSilentAudioKeepAliveIfOemFreezer() {
        val mfg = (Build.MANUFACTURER ?: "").lowercase()
        if (mfg != "infinix" && mfg != "tecno" && mfg != "itel") return
        if (silentTrack != null) return

        try {
            val sampleRate = 8000
            val numFrames = sampleRate // 1 second = 8 KB zero buffer
            val silence = ByteArray(numFrames) { 0x80.toByte() } // 0x80 is digital silence in unsigned 8-bit PCM

            val attrs = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()

            val format = AudioFormat.Builder()
                .setSampleRate(sampleRate)
                .setEncoding(AudioFormat.ENCODING_PCM_8BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .build()

            val track = AudioTrack(
                attrs,
                format,
                silence.size,
                AudioTrack.MODE_STATIC,
                android.media.AudioManager.AUDIO_SESSION_ID_GENERATE
            )
            track.write(silence, 0, silence.size)
            track.setLoopPoints(0, numFrames, -1)
            track.setVolume(0.0f)
            track.play()
            silentTrack = track
            Log.i(TAG, "OEM freezer shield (silent AudioMix) active for $mfg")
        } catch (e: Exception) {
            Log.w(TAG, "Silent AudioMix init failed: ${e.message}")
        }
    }
}
