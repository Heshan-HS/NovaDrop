package com.example.notch_drop_android

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.EventChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.ServerSocket
import java.net.URL
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Thread-safe singleton bridging native Android services (Notifications, Calls, Battery)
 * to:
 *  1) Flutter EventChannel / WebSocket when UI is in foreground
 *  2) Direct Kotlin HTTP POST /event over Wi-Fi (bypassing VPN)
 *  3) Native Kotlin HTTP server on :48903 (runs independently of Flutter UI isolate!)
 */
object NovaEventBus {
    private const val TAG = "NovaDropNative"
    private const val PREFS_NAME = "novadrop_native_bridge"
    private const val KEY_LAPTOP_IP = "last_laptop_ip"
    private const val KEY_DEVICE_ID = "device_id"
    private const val KEY_DEVICE_NAME = "device_name"
    private const val LAN_TOKEN = "notchdrop-private-lan-2026"
    private const val NATIVE_EVENT_PORT = 48903

    private val mainHandler = Handler(Looper.getMainLooper())
    private val bgExecutor = Executors.newSingleThreadExecutor()
    private val seqCounter = AtomicLong(0)
    private val eventBuffer = CopyOnWriteArrayList<Map<String, Any?>>()
    private val serverStarted = AtomicBoolean(false)

    @Volatile
    private var appContext: Context? = null

    @Volatile
    var eventSink: EventChannel.EventSink? = null

    @Volatile
    var isUiInForeground: Boolean = false

    fun ensureNativeServerStarted(context: Context? = null) {
        if (context != null) appContext = context.applicationContext
        if (!serverStarted.compareAndSet(false, true)) return
        Thread {
            try {
                val server = ServerSocket(NATIVE_EVENT_PORT)
                server.reuseAddress = true
                Log.i(TAG, "Native event server listening on :$NATIVE_EVENT_PORT")
                while (true) {
                    val sock = server.accept()
                    Thread {
                        try {
                            sock.soTimeout = 2000
                            val reader = BufferedReader(InputStreamReader(sock.getInputStream()))
                            val requestLine = reader.readLine() ?: ""
                            var line: String?
                            while (true) {
                                line = reader.readLine()
                                if (line == null || line.isEmpty()) break
                            }
                            val jsonBody = if (requestLine.startsWith("GET /ping")) {
                                val prefs = appContext?.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                                val model = android.os.Build.MODEL ?: "Android"
                                val devId = prefs?.getString(KEY_DEVICE_ID, null) ?: "android_${model.replace(" ", "_")}"
                                val devName = prefs?.getString(KEY_DEVICE_NAME, null) ?: model
                                JSONObject()
                                    .put("app", "notchdrop")
                                    .put("platform", "android")
                                    .put("deviceId", devId)
                                    .put("name", devName)
                                    .toString()
                            } else {
                                var since = 0L
                                val m = Regex("""since=(\d+)""").find(requestLine)
                                if (m != null) since = m.groupValues[1].toLongOrNull() ?: 0L

                                val list = getEventsSince(since)
                                val arr = JSONArray()
                                for (item in list) arr.put(JSONObject(item))
                                JSONObject().put("events", arr).toString()
                            }
                            val bodyBytes = jsonBody.toByteArray(Charsets.UTF_8)

                            val out = sock.getOutputStream()
                            val headers = "HTTP/1.1 200 OK\r\n" +
                                "Content-Type: application/json\r\n" +
                                "Content-Length: ${bodyBytes.size}\r\n" +
                                "Connection: close\r\n\r\n"
                            out.write(headers.toByteArray(Charsets.US_ASCII))
                            out.write(bodyBytes)
                            out.flush()
                        } catch (_: Exception) {
                        } finally {
                            try { sock.close() } catch (_: Exception) {}
                        }
                    }.start()
                }
            } catch (e: Exception) {
                Log.e(TAG, "Native server error: ${e.message}")
                serverStarted.set(false)
            }
        }.start()
    }

    fun saveTarget(context: Context, laptopIp: String, deviceId: String, deviceName: String) {
        Log.i(TAG, "Saved laptop target IP=$laptopIp device=$deviceName")
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_LAPTOP_IP, laptopIp)
            .putString(KEY_DEVICE_ID, deviceId)
            .putString(KEY_DEVICE_NAME, deviceName)
            .apply()
    }

    fun getEventsSince(sinceSeq: Long): List<Map<String, Any?>> {
        return eventBuffer.filter { ((it["seq"] as? Number)?.toLong() ?: 0L) > sinceSeq }
    }

    @Suppress("DEPRECATION")
    private fun findWifiNetwork(context: Context): Network? {
        return try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            for (net in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(net) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                    !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                ) {
                    return net
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    fun emit(context: Context?, event: Map<String, Any?>) {
        ensureNativeServerStarted()
        val seq = seqCounter.incrementAndGet()
        val stored = HashMap(event)
        stored["seq"] = seq
        if (context != null) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            stored["deviceId"] = prefs.getString(KEY_DEVICE_ID, "android") ?: "android"
            stored["deviceName"] = prefs.getString(KEY_DEVICE_NAME, "Android Phone") ?: "Android Phone"
        }
        eventBuffer.add(stored)
        while (eventBuffer.size > 40) {
            eventBuffer.removeAt(0)
        }
        Log.i(TAG, "Emit seq=$seq type=${stored["type"]} fg=$isUiInForeground")

        val sink = eventSink
        if (sink != null && isUiInForeground) {
            mainHandler.post {
                try {
                    sink.success(stored)
                } catch (_: Exception) {}
            }
            return
        }

        if (context == null) return
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val laptopIp = prefs.getString(KEY_LAPTOP_IP, null)
        if (laptopIp == null) {
            Log.w(TAG, "No saved laptopIp yet for direct push (buffered at seq=$seq)")
            return
        }

        bgExecutor.execute {
            try {
                val cleanIp = laptopIp.removePrefix("::ffff:")
                val url = URL("http://$cleanIp:48902/event")
                val wifiNet = findWifiNetwork(context)
                var sent = false
                if (wifiNet != null) {
                    try {
                        val conn = wifiNet.openConnection(url) as HttpURLConnection
                        sendJsonPost(conn, stored)
                        sent = true
                        Log.i(TAG, "Direct WiFi POST OK -> $cleanIp:48902/event")
                    } catch (e: Exception) {
                        Log.w(TAG, "WiFi POST failed: ${e.message}")
                    }
                }
                if (!sent) {
                    val conn = url.openConnection() as HttpURLConnection
                    sendJsonPost(conn, stored)
                    Log.i(TAG, "Fallback POST OK -> $cleanIp:48902/event")
                }
            } catch (e: Exception) {
                Log.w(TAG, "All POST attempts failed: ${e.message}")
            }
        }
    }

    private fun sendJsonPost(conn: HttpURLConnection, payload: Map<String, Any?>) {
        conn.apply {
            requestMethod = "POST"
            connectTimeout = 2000
            readTimeout = 2000
            doOutput = true
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
            setRequestProperty("x-notch-token", LAN_TOKEN)
        }
        OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { writer ->
            writer.write(JSONObject(payload).toString())
        }
        conn.responseCode
        conn.disconnect()
    }
}
