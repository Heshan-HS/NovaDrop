package com.example.notch_drop_android

import java.net.URLDecoder
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * The same pairing rules as shared_core/lib/notch_security.dart, for the code that runs
 * while the Flutter app is closed. Change both together. The fixed values in
 * windows_notch/test/notch_security_test.dart are right for both.
 *
 * Base64 is written here because java.util.Base64 needs Android 8 and android.util.Base64
 * does not exist in unit tests.
 */
object NovaCrypto {
    const val TO_SERVER = "c2s"
    const val TO_CLIENT = "s2c"
    private val random = SecureRandom()
    private const val URL_ABC = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    private const val STD_ABC = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    private val keyShape = Regex("^[A-Za-z0-9_-]{43}$")
    private val idShape = Regex("^[A-Za-z0-9_.-]{1,80}$")
    private val nonceShape = Regex("^[A-Za-z0-9_-]{22}$")

    fun isKey(v: String?) = v != null && keyShape.matches(v)
    fun isId(v: String?) = v != null && idShape.matches(v)
    fun isNonce(v: String?) = v != null && nonceShape.matches(v)

    fun encode(data: ByteArray, url: Boolean, pad: Boolean): String {
        val abc = if (url) URL_ABC else STD_ABC
        val out = StringBuilder()
        var i = 0
        while (i < data.size) {
            val left = data.size - i
            val n = ((data[i].toInt() and 255) shl 16) or
                (if (left > 1) (data[i + 1].toInt() and 255) shl 8 else 0) or
                (if (left > 2) data[i + 2].toInt() and 255 else 0)
            out.append(abc[(n shr 18) and 63]).append(abc[(n shr 12) and 63])
            if (left > 1) out.append(abc[(n shr 6) and 63]) else if (pad) out.append('=')
            if (left > 2) out.append(abc[n and 63]) else if (pad) out.append('=')
            i += 3
        }
        return out.toString()
    }

    fun decode(text: String): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        var bits = 0
        var count = 0
        for (c in text.trimEnd('=')) {
            val v = when (c) {
                '-' -> 62
                '_' -> 63
                else -> STD_ABC.indexOf(c)
            }
            require(v >= 0) { "Not base64" }
            bits = (bits shl 6) or v
            count += 6
            if (count >= 8) {
                count -= 8
                out.write((bits shr count) and 255)
            }
        }
        return out.toByteArray()
    }

    fun newNonce(): String {
        val b = ByteArray(16)
        random.nextBytes(b)
        return encode(b, url = true, pad = false)
    }

    fun same(a: String, b: String) =
        MessageDigest.isEqual(a.toByteArray(Charsets.UTF_8), b.toByteArray(Charsets.UTF_8))

    private fun mac(key: String, parts: List<String>): ByteArray {
        val m = Mac.getInstance("HmacSHA256")
        m.init(SecretKeySpec(decode(key), "HmacSHA256"))
        return m.doFinal(parts.joinToString("\n").toByteArray(Charsets.UTF_8))
    }

    class Session(val key: String, private val cn: String, val sn: String) {
        fun proof(serverId: String, clientId: String) =
            encode(mac(key, listOf("nova2", "server", cn, sn, serverId, clientId)), url = true, pad = true)

        fun sign(method: String, path: String, clientId: String, extra: List<String> = emptyList()) =
            encode(mac(key, listOf("nova2", "client", cn, sn, method, path, clientId) + extra), url = true, pad = true)

        private fun cipher(mode: Int, direction: String, counter: Int): Cipher {
            val iv = ByteBuffer.allocate(12).putInt(8, counter).array()
            val k = mac(key, listOf("nova2", "seal", direction, cn, sn))
            return Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(mode, SecretKeySpec(k, "AES"), GCMParameterSpec(128, iv))
            }
        }

        fun seal(direction: String, counter: Int, text: String): String =
            encode(cipher(Cipher.ENCRYPT_MODE, direction, counter).doFinal(text.toByteArray(Charsets.UTF_8)), url = false, pad = true)

        fun open(direction: String, counter: Int, sealed: String): String =
            String(cipher(Cipher.DECRYPT_MODE, direction, counter).doFinal(decode(sealed)), Charsets.UTF_8)
    }

    /** The answering side: remembers each hello for a short time and lets it be used once. */
    class Gate(private val keyFor: (String) -> String?) {
        private class Waiting(val from: String, val cn: String, val until: Long)
        private val waiting = LinkedHashMap<String, Waiting>()

        /** The proof and the number to answer with, or null when [from] is not paired. */
        @Synchronized
        fun hello(from: String?, cn: String?, selfId: String): Pair<String, String>? {
            if (!isId(from) || !isNonce(cn)) return null
            val key = keyFor(from!!) ?: return null
            val now = System.nanoTime()
            waiting.values.removeAll { it.until - now < 0 }
            while (waiting.size >= 1000) waiting.remove(waiting.keys.first())
            val sn = newNonce()
            waiting[sn] = Waiting(from, cn!!, now + 30_000_000_000L)
            return Pair(sn, Session(key, cn, sn).proof(selfId, from))
        }

        @Synchronized
        fun check(method: String, path: String, from: String?, sn: String?, signature: String?): Session? {
            if (from == null || sn == null || signature == null) return null
            val w = waiting.remove(sn) ?: return null
            if (w.from != from || w.until - System.nanoTime() < 0) return null
            val s = Session(keyFor(from) ?: return null, w.cn, sn)
            return if (same(s.sign(method, path, from), signature)) s else null
        }
    }

    fun queryValue(path: String, name: String): String? =
        path.substringAfter('?', "").split('&')
            .firstOrNull { it.startsWith("$name=") }
            ?.let { URLDecoder.decode(it.substringAfter('='), "UTF-8") }
}
