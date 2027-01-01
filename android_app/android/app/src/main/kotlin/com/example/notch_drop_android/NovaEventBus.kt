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
import java.io.InputStream
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.ServerSocket
import java.net.Socket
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
 *
 * Every event is encrypted for one paired laptop. See NovaCrypto.
 */
object NovaEventBus {
    private const val TAG = "NovaDropNative"
    private const val PREFS_NAME = "novadrop_native_bridge"
    private const val KEY_LAPTOP_IP = "last_laptop_ip"
    private const val KEY_DEVICE_ID = "device_id"
    private const val KEY_DEVICE_NAME = "device_name"
    private const val KEY_LAPTOP_ID = "last_laptop_id"
    private const val KEY_LAPTOPS = "laptop_keys"
    private const val NATIVE_EVENT_PORT = 48903

    private val mainHandler = Handler(Looper.getMainLooper())
    private val bgExecutor = Executors.newSingleThreadExecutor()
    private val seqCounter = AtomicLong(0)
    private val eventBuffer = CopyOnWriteArrayList<Map<String, Any?>>()
    private val serverStarted = AtomicBoolean(false)
    private val gate = NovaCrypto.Gate { id -> laptopKey(id) }

    /** Few helpers only, so a flood of connections cannot use up the phone. */
    private val helpers = java.util.concurrent.ThreadPoolExecutor(
        0, 8, 10, java.util.concurrent.TimeUnit.SECONDS, java.util.concurrent.SynchronousQueue()
    )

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
                    try {
                        helpers.execute { answer(sock) }
                    } catch (_: java.util.concurrent.RejectedExecutionException) {
                        try { sock.close() } catch (_: Exception) {}
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Native server error: ${e.message}")
                serverStarted.set(false)
            }
        }.start()
    }

    private fun prefs(context: Context?) =
        (context ?: appContext)?.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun laptopKey(id: String): String? = try {
        JSONObject(prefs(null)?.getString(KEY_LAPTOPS, null) ?: "{}")
            .optString(id).takeIf { NovaCrypto.isKey(it) }
    } catch (_: Exception) {
        null
    }

    /** Reads only the first lines of a request, and not more than 8 KB of them. */
    private fun readHead(input: InputStream): List<String> {
        val text = StringBuilder()
        while (text.length < 8192) {
            val c = input.read()
            if (c < 0) break
            text.append(c.toChar())
            if (text.endsWith("\r\n\r\n")) break
        }
        return text.split("\r\n")
    }

    private fun answer(sock: Socket) {
        try {
            sock.soTimeout = 2000
            val lines = readHead(sock.getInputStream())
            val first = lines.first().split(" ")
            val method = first.getOrElse(0) { "" }
            val path = first.getOrElse(1) { "" }
            val headers = lines.drop(1).filter { it.contains(':') }.associate {
                it.substringBefore(':').trim().lowercase() to it.substringAfter(':').trim()
            }
            val selfId = prefs(null)?.getString(KEY_DEVICE_ID, null)
            val body: String? = when {
                method != "GET" || selfId == null -> null
                path == "/ping" -> JSONObject()
                    .put("app", "notchdrop")
                    .put("v", 2)
                    .put("platform", "android")
                    .put("deviceId", selfId)
                    .put("name", prefs(null)?.getString(KEY_DEVICE_NAME, null) ?: android.os.Build.MODEL)
                    .toString()
                path.startsWith("/hello?") -> gate.hello(
                    NovaCrypto.queryValue(path, "from"),
                    NovaCrypto.queryValue(path, "cn"),
                    selfId
                )?.let { (sn, proof) ->
                    JSONObject()
                        .put("v", 2)
                        .put("id", selfId)
                        .put("sn", sn)
                        .put("proofs", JSONArray().put(proof))
                        .toString()
                }
                path.startsWith("/events?") -> {
                    val laptopId = headers["x-notch-device-id"]
                    gate.check(method, path, laptopId, headers["x-notch-nonce"], headers["x-notch-signature"])
                        ?.let { session ->
                            appContext?.let { c ->
                                saveTarget(c, laptopId!!, sock.inetAddress.hostAddress ?: "")
                            }
                            val since = NovaCrypto.queryValue(path, "since")?.toLongOrNull() ?: 0L
                            val arr = JSONArray()
                            for (item in getEventsSince(since)) arr.put(JSONObject(item))
                            session.seal(NovaCrypto.TO_CLIENT, 0, JSONObject().put("events", arr).toString())
                        }
                }
                else -> null
            }
            val bytes = (body ?: "").toByteArray(Charsets.UTF_8)
            val out = sock.getOutputStream()
            out.write(
                ("HTTP/1.1 ${if (body == null) "403 Forbidden" else "200 OK"}\r\n" +
                    "Content-Type: application/json\r\n" +
                    "Content-Length: ${bytes.size}\r\n" +
                    "Connection: close\r\n\r\n").toByteArray(Charsets.US_ASCII)
            )
            out.write(bytes)
            out.flush()
        } catch (_: Exception) {
        } finally {
            try { sock.close() } catch (_: Exception) {}
        }
    }

    /** Replaces every key at once, so a laptop that was removed cannot ask again. */
    fun setLaptops(context: Context, deviceId: String, deviceName: String, keys: Map<String, String>) {
        appContext = context.applicationContext
        prefs(context)!!.edit()
            .putString(KEY_DEVICE_ID, deviceId)
            .putString(KEY_DEVICE_NAME, deviceName)
            .putString(KEY_LAPTOPS, JSONObject(keys).toString())
            .apply()
    }

    /** Call only after the laptop has proved its key. Alerts go to this address. */
    fun saveTarget(context: Context, laptopId: String, laptopIp: String) {
        val p = prefs(context)!!
        if (p.getString(KEY_LAPTOP_ID, null) == laptopId && p.getString(KEY_LAPTOP_IP, null) == laptopIp) return
        p.edit().putString(KEY_LAPTOP_ID, laptopId).putString(KEY_LAPTOP_IP, laptopIp).apply()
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
        val laptopId = prefs.getString(KEY_LAPTOP_ID, null)
        val selfId = prefs.getString(KEY_DEVICE_ID, null)
        val key = laptopId?.let { laptopKey(it) }
        if (laptopIp == null || laptopId == null || selfId == null || key == null) {
            Log.w(TAG, "No saved laptopIp yet for direct push (buffered at seq=$seq)")
            return
        }

        bgExecutor.execute {
            try {
                val cleanIp = laptopIp.removePrefix("::ffff:")
                val wifiNet = findWifiNetwork(context)
                val open: (String, Network?) -> HttpURLConnection = { path, net ->
                    val url = URL("http://$cleanIp:48902$path")
                    (net?.openConnection(url) ?: url.openConnection()) as HttpURLConnection
                }
                val sent = wifiNet != null && try {
                    sendEvent({ open(it, wifiNet) }, selfId, laptopId, key, stored)
                } catch (e: Exception) {
                    Log.w(TAG, "WiFi POST failed: ${e.message}")
                    false
                }
                if (!sent) sendEvent({ open(it, null) }, selfId, laptopId, key, stored)
            } catch (e: Exception) {
                Log.w(TAG, "All POST attempts failed: ${e.message}")
            }
        }
    }

    /** Sends one event only after the other side has proved that it is the paired laptop. */
    private fun sendEvent(
        open: (String) -> HttpURLConnection,
        selfId: String,
        laptopId: String,
        key: String,
        payload: Map<String, Any?>
    ): Boolean {
        val cn = NovaCrypto.newNonce()
        val hello = open("/hello?from=$selfId&cn=$cn").apply {
            connectTimeout = 2000
            readTimeout = 2000
            instanceFollowRedirects = false
        }
        val session = try {
            if (hello.responseCode != 200) return false
            val text = hello.inputStream.use { input ->
                val buf = ByteArray(8192)
                var n = 0
                while (n < buf.size) {
                    val got = input.read(buf, n, buf.size - n)
                    if (got < 0) break
                    n += got
                }
                String(buf, 0, n, Charsets.UTF_8)
            }
            val json = JSONObject(text)
            val sn = json.optString("sn")
            if (json.optString("id") != laptopId || !NovaCrypto.isNonce(sn)) return false
            val s = NovaCrypto.Session(key, cn, sn)
            val mine = s.proof(laptopId, selfId)
            val proofs = json.optJSONArray("proofs") ?: return false
            if ((0 until proofs.length()).none { NovaCrypto.same(proofs.optString(it), mine) }) return false
            s
        } finally {
            hello.disconnect()
        }
        val post = open("/event").apply {
            requestMethod = "POST"
            connectTimeout = 2000
            readTimeout = 2000
            instanceFollowRedirects = false
            doOutput = true
            setRequestProperty("Content-Type", "text/plain")
            setRequestProperty("x-notch-device-id", selfId)
            setRequestProperty("x-notch-nonce", session.sn)
            setRequestProperty("x-notch-signature", session.sign("POST", "/event", selfId))
        }
        return try {
            OutputStreamWriter(post.outputStream, Charsets.UTF_8).use {
                it.write(session.seal(NovaCrypto.TO_SERVER, 0, JSONObject(payload).toString()))
            }
            post.responseCode == 200
        } finally {
            post.disconnect()
        }
    }
}
