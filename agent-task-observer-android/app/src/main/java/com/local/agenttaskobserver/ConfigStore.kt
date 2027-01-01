package com.local.agenttaskobserver

import android.content.Context
import android.net.Uri
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL

enum class AccessMode(val key: String, val label: String, val subtitle: String) {
    PRIVATE("private", "私有", "公司内网 / VPN"),
    PUBLIC("public", "公有", "个人电脑 / Tailscale"),
    USB("usb", "USB", "数据线端口转发")
}

data class ModeEndpoint(val baseUrl: String, val token: String, val mode: AccessMode) {
    val isConfigured: Boolean get() = baseUrl.isNotBlank() && token.isNotBlank()

    fun webUrl(): String {
        val clean = baseUrl.trim().trimEnd('/')
        return "$clean/"
    }

    fun apiUrl(path: String): String {
        val clean = baseUrl.trim().trimEnd('/')
        return "$clean$path"
    }
}

data class PastedLink(val baseUrl: String, val token: String, val pairCode: String)

data class PairExchangeResult(
    val token: String? = null,
    val httpCode: Int = 0,
    val networkError: String? = null
)

object ConfigStore {
    private const val PREFS = "ato_android_prefs"
    private const val KEY_MODE = "active_mode"
    private const val KEY_NOTIFY = "notify_enabled"
    private const val KEY_OVERLAY_ENABLED = "overlay_enabled"
    private const val KEY_OVERLAY_MANUAL_HIDDEN = "overlay_manual_hidden"
    private const val KEY_OVERLAY_HIDE_UNTIL = "overlay_hide_until_ms"
    private const val KEY_OVERLAY_SCHED_ENABLED = "overlay_hide_sched_enabled"
    private const val KEY_OVERLAY_SCHED_START = "overlay_hide_sched_start"
    private const val KEY_OVERLAY_SCHED_END = "overlay_hide_sched_end"
    private const val KEY_OVERLAY_X = "overlay_pos_x"
    private const val KEY_OVERLAY_Y = "overlay_pos_y"

    fun activeMode(ctx: Context): AccessMode {
        val raw = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_MODE, AccessMode.PRIVATE.key)
        return AccessMode.values().firstOrNull { it.key == raw } ?: AccessMode.PRIVATE
    }

    fun setActiveMode(ctx: Context, mode: AccessMode) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_MODE, mode.key).apply()
    }

    fun isNotifyEnabled(ctx: Context): Boolean =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_NOTIFY, true)

    fun setNotifyEnabled(ctx: Context, enabled: Boolean) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_NOTIFY, enabled).apply()
    }

    fun isOverlayEnabled(ctx: Context): Boolean =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_OVERLAY_ENABLED, false)

    fun setOverlayEnabled(ctx: Context, enabled: Boolean) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_OVERLAY_ENABLED, enabled).apply()
    }

    fun isOverlayManuallyHidden(ctx: Context): Boolean =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_OVERLAY_MANUAL_HIDDEN, false)

    fun setOverlayManuallyHidden(ctx: Context, hidden: Boolean) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_OVERLAY_MANUAL_HIDDEN, hidden).apply()
    }

    fun overlayHideUntilMs(ctx: Context): Long =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getLong(KEY_OVERLAY_HIDE_UNTIL, 0L)

    fun setOverlayHideUntilMs(ctx: Context, untilMs: Long) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putLong(KEY_OVERLAY_HIDE_UNTIL, untilMs).apply()
    }

    fun showOverlayNow(ctx: Context) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_OVERLAY_ENABLED, true)
            .putBoolean(KEY_OVERLAY_MANUAL_HIDDEN, false)
            .putLong(KEY_OVERLAY_HIDE_UNTIL, 0L)
            .apply()
    }

    fun isOverlayHideScheduleEnabled(ctx: Context): Boolean =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_OVERLAY_SCHED_ENABLED, false)

    fun overlayHideStartMinute(ctx: Context): Int =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getInt(KEY_OVERLAY_SCHED_START, FloatingSchedule.DEFAULT_HIDE_START_MINUTE)

    fun overlayHideEndMinute(ctx: Context): Int =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getInt(KEY_OVERLAY_SCHED_END, FloatingSchedule.DEFAULT_HIDE_END_MINUTE)

    fun saveOverlayHideSchedule(ctx: Context, enabled: Boolean, startMinute: Int, endMinute: Int) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_OVERLAY_SCHED_ENABLED, enabled)
            .putInt(KEY_OVERLAY_SCHED_START, FloatingSchedule.clampMinute(startMinute))
            .putInt(KEY_OVERLAY_SCHED_END, FloatingSchedule.clampMinute(endMinute))
            .apply()
    }

    fun overlayPosition(ctx: Context): Pair<Int, Int>? {
        val sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!sp.contains(KEY_OVERLAY_X) || !sp.contains(KEY_OVERLAY_Y)) return null
        return sp.getInt(KEY_OVERLAY_X, 0) to sp.getInt(KEY_OVERLAY_Y, 0)
    }

    fun saveOverlayPosition(ctx: Context, x: Int, y: Int) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putInt(KEY_OVERLAY_X, x)
            .putInt(KEY_OVERLAY_Y, y)
            .apply()
    }

    fun endpoint(ctx: Context, mode: AccessMode = activeMode(ctx)): ModeEndpoint {
        val sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val defaultUrl = if (mode == AccessMode.USB) "http://127.0.0.1:17865" else ""
        val savedUrl = sp.getString("url_${mode.key}", null)
        val url = if (savedUrl.isNullOrBlank()) defaultUrl else savedUrl
        var tok = sp.getString("token_${mode.key}", "") ?: ""
        if (tok.isBlank() && mode == AccessMode.USB) {
            // Reuse the Private mode token when plugging in USB if no separate USB token is set.
            tok = sp.getString("token_${AccessMode.PRIVATE.key}", "") ?: ""
        }
        return ModeEndpoint(url, tok, mode)
    }

    private const val PRIVATE_HISTORY = "verified_private_urls"

    internal fun privateHistory(ctx: Context): List<String> =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(PRIVATE_HISTORY, null)
            .orEmpty().split(',').mapNotNull(PrivateMac::address).distinct().take(4)

    // Only called after both identity verification and a live authenticated snapshot.
    internal fun rememberPrivate(ctx: Context, expected: ModeEndpoint, address: String): Boolean {
        require(PrivateMac.address(address) == address)
        if (expected.mode != AccessMode.PRIVATE || endpoint(ctx) != expected) return false
        val previous = privateHistory(ctx)
        val history = (listOf(address) + previous).distinct().take(4)
        if (previous == history && expected.baseUrl == address) return true
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString("url_${AccessMode.PRIVATE.key}", address)
            .putString(PRIVATE_HISTORY, history.joinToString(","))
            .apply()
        return true
    }

    fun inferMode(baseUrl: String): AccessMode {
        val uri = runCatching { Uri.parse(baseUrl.trim()) }.getOrNull()
        val host = uri?.host?.lowercase().orEmpty()
        val scheme = uri?.scheme?.lowercase().orEmpty()
        if (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return AccessMode.USB
        }
        val isIpv4 = host.matches(Regex("^\\d{1,3}(\\.\\d{1,3}){3}$"))
        if (scheme == "https" || (!isIpv4 && host.isNotEmpty())) {
            return AccessMode.PUBLIC
        }
        return AccessMode.PRIVATE
    }

    fun saveEndpoint(ctx: Context, mode: AccessMode, baseUrl: String, token: String) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString("url_${mode.key}", baseUrl.trim().trimEnd('/'))
            .putString("token_${mode.key}", token.trim())
            .apply()
    }

    fun saveEndpointSync(ctx: Context, mode: AccessMode, baseUrl: String, token: String): Boolean {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString("url_${mode.key}", baseUrl.trim().trimEnd('/'))
            .putString("token_${mode.key}", token.trim())
            .commit()
    }

    fun rotateToken(baseUrl: String, currentToken: String, timeoutMs: Int = 5000): Pair<Int, String?> {
        val url = baseUrl.trim().trimEnd('/') + "/api/token/rotate"
        val (code, body) = httpPostJson(url, currentToken.trim(), "{}", timeoutMs)
        if (code !in 200..299) return code to null
        val fresh = runCatching { JSONObject(body).optString("token").trim() }.getOrDefault("")
        return code to fresh.ifEmpty { null }
    }

    // Parse a pasted Mac link: either legacy ?token= or a one-time ?pair= code.
    fun parsePastedLink(raw: String): PastedLink? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val uri = runCatching { Uri.parse(trimmed) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase() ?: return null
        if (scheme != "http" && scheme != "https") return null
        val host = uri.host ?: return null
        val portPart = if (uri.port != -1) ":${uri.port}" else ""
        val base = "$scheme://$host$portPart"
        val token = uri.getQueryParameter("token").orEmpty()
        val pair = uri.getQueryParameter("pair").orEmpty()
        return PastedLink(base, token, pair)
    }

    fun exchangePairCode(baseUrl: String, code: String, timeoutMs: Int = 4000): PairExchangeResult {
        val url = baseUrl.trim().trimEnd('/') + "/api/pair"
        val payload = JSONObject().put("code", code).toString()
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
        }
        return try {
            OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(payload) }
            val respCode = conn.responseCode
            if (respCode !in 200..299) return PairExchangeResult(httpCode = respCode)
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            val tok = JSONObject(body).optString("token").trim().ifEmpty { null }
            PairExchangeResult(token = tok, httpCode = respCode)
        } catch (e: Exception) {
            PairExchangeResult(networkError = e.javaClass.simpleName)
        } finally {
            conn.disconnect()
        }
    }

    fun httpGet(
        url: String,
        token: String,
        timeoutMs: Int = 4000,
        onConnection: (HttpURLConnection) -> Unit = {}
    ): Pair<Int, String> {
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            instanceFollowRedirects = false
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            setRequestProperty("Authorization", "Bearer $token")
        }
        return try {
            onConnection(conn)
            val code = conn.responseCode
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val body = stream?.bufferedReader()?.use { it.readText() }.orEmpty()
            code to body
        } finally {
            conn.disconnect()
        }
    }

    fun httpPostJson(url: String, token: String, jsonBody: String, timeoutMs: Int = 5000): Pair<Int, String> {
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            instanceFollowRedirects = false
            doOutput = true
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            setRequestProperty("Authorization", "Bearer $token")
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
        }
        return try {
            OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(jsonBody) }
            val code = conn.responseCode
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val body = stream?.bufferedReader()?.use { it.readText() }.orEmpty()
            code to body
        } finally {
            conn.disconnect()
        }
    }
}
