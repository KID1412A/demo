package com.local.agenttaskobserver

import org.json.JSONObject
import java.io.DataInputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Wire format shared with PrivateMacDiscovery in WebServer.swift. No credentials in discovery requests. */
internal object PrivateMac {
    const val TYPE = "_ato-mac._tcp."
    private val input = Regex("(?:http://)?([0-9.]+)(?::([0-9]{1,5}))?/?")
    private val random = SecureRandom()

    fun address(value: String): String? {
        val match = input.matchEntire(value.trim()) ?: return null
        val host = match.groupValues[1]
        val parts = host.split('.')
        if (parts.size != 4 || parts.any { it.length !in 1..3 || it.toInt() !in 0..255 || it.toInt().toString() != it }) return null
        if (parts[0].toInt() !in 1..223 || parts[0] == "127" || host.startsWith("169.254.") || parts.last() == "255") return null
        val port = match.groupValues[2].toIntOrNull() ?: 17865
        return if (port in 1..65535) "http://$host:$port" else null
    }

    private fun mac(key: String, message: String): ByteArray = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key.toByteArray(), "HmacSHA256"))
        doFinal(message.toByteArray())
    }

    // Only use IPs and port from the authenticated record, never arbitrary NSD answers.
    fun candidates(record: ByteArray, key: String): List<String> {
        if (record.size !in 40..252 || key.isBlank()) return emptyList()
        return runCatching {
            val box = Base64.getDecoder().decode(record)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(mac(key, "ato-discovery-v1"), "AES"), GCMParameterSpec(128, box, 0, 12))
            val text = String(cipher.doFinal(box, 12, box.size - 12), Charsets.UTF_8)
            val (port, ips) = text.split('|', limit = 2)
            ips.split(',').take(8).mapNotNull { address("$it:$port") }.distinct()
        }.getOrDefault(emptyList())
    }

    fun expectedProof(baseUrl: String, key: String, nonce: String): ByteArray =
        Base64.getEncoder().encode(mac(key, "ato-proof-v1|$nonce|${baseUrl.removePrefix("http://")}"))

    class Unverified : IOException("Mac identity not confirmed")

    inline fun checkDashboard(
        baseUrl: String, key: String,
        noinline open: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
        snapshot: () -> Pair<Int, String>
    ): String? = try {
        verify(baseUrl, key, open = open)
        val (status, body) = snapshot()
        when {
            status == 401 -> "配对已失效，请重新扫码。"
            status != 200 || JSONObject(body).optJSONArray("tasks") == null -> "Mac 看板响应异常，请稍后重试。"
            else -> null
        }
    } catch (_: Unverified) {
        "无法验证这台 Mac。请检查地址、Mac 版本和配对状态。"
    } catch (_: IOException) {
        ""
    } catch (_: Exception) {
        "Mac 看板响应异常，请稍后重试。"
    }

    fun verify(
        baseUrl: String, key: String, timeoutMs: Int = 1400,
        open: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection }
    ) {
        if (address(baseUrl) != baseUrl || key.isBlank()) throw Unverified()
        val nonce = ByteArray(16).also(random::nextBytes).joinToString("") { "%02x".format(it) }
        val expected = expectedProof(baseUrl, key, nonce)
        val conn = open(URL("$baseUrl/api/identity?nonce=$nonce"))
        try {
            conn.instanceFollowRedirects = false
            conn.useCaches = false
            conn.connectTimeout = timeoutMs
            conn.readTimeout = timeoutMs
            if (conn.responseCode != 200 || conn.contentLength != expected.size) throw Unverified()
            val actual = ByteArray(expected.size)
            DataInputStream(conn.inputStream).use { it.readFully(actual) }
            if (!MessageDigest.isEqual(expected, actual)) throw Unverified()
        } finally {
            conn.disconnect()
        }
    }
}
