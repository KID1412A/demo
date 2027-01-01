package com.local.agenttaskobserver

import android.content.Context
import android.util.Log
import org.json.JSONObject
import java.net.HttpURLConnection
import java.util.concurrent.Callable
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Process-wide owner of the Mac dashboard snapshot. The foreground WebView and the
 * background monitor both call [snapshot]; concurrent callers share one network request.
 */
object SnapshotRepository {
    data class Result(
        val body: String?,
        val requestSucceeded: Boolean,
        val lastSuccessAtMs: Long,
        val error: String? = null
    ) {
        val hasData: Boolean get() = body != null
        val isStale: Boolean get() = hasData && !requestSucceeded
    }

    private const val TAG = "ATO_SNAPSHOT"
    private const val FRESH_MS = 2_000L
    private const val WAIT_MS = 9_000L

    internal var snapshotRequest: (ModeEndpoint, (HttpURLConnection) -> Unit) -> Pair<Int, String> =
        { endpoint, onConnection ->
            // The saved IP may have been reassigned while the phone was asleep.
            if (endpoint.mode == AccessMode.PRIVATE) PrivateMac.verify(endpoint.baseUrl, endpoint.token)
            ConfigStore.httpGet(endpoint.apiUrl("/api/snapshot"), endpoint.token, 3500, onConnection)
        }

    /** A cancelled connection must not remain the only thread available for reconnecting. */
    private val executor = Executors.newCachedThreadPool { task ->
        Thread(task, "ATO_SNAPSHOT").apply { isDaemon = true }
    }
    private val lock = Any()

    @Volatile
    private var cachedBody: String? = null

    @Volatile
    private var cachedEndpoint: ModeEndpoint? = null

    @Volatile
    private var lastSuccessAtMs: Long = 0L

    private class RequestState {
        private val cancelled = AtomicBoolean(false)

        @Volatile
        private var connection: HttpURLConnection? = null

        val isCancelled: Boolean get() = cancelled.get()

        fun attach(newConnection: HttpURLConnection) {
            connection = newConnection
            if (isCancelled) runCatching { newConnection.disconnect() }
        }

        fun cancel(future: FutureTask<Result>) {
            if (!cancelled.compareAndSet(false, true)) return
            runCatching { connection?.disconnect() }
            future.cancel(true)
        }
    }

    private class ActiveRequest(
        val endpoint: ModeEndpoint,
        val state: RequestState,
        val future: FutureTask<Result>
    ) {
        fun cancel() = state.cancel(future)
    }

    @Volatile
    private var inFlight: ActiveRequest? = null

    fun snapshot(ctx: Context, force: Boolean = false): Result {
        val appCtx = ctx.applicationContext
        val endpoint = ConfigStore.endpoint(appCtx)
        val request: ActiveRequest
        synchronized(lock) {
            val cached = cachedBody
            val age = System.currentTimeMillis() - lastSuccessAtMs
            if (!force && cached != null && cachedEndpoint == endpoint && age in 0..FRESH_MS) {
                return Result(withMetadata(cached, stale = false, lastSuccessAtMs), true, lastSuccessAtMs)
            }
            val existing = inFlight
            if (existing != null && existing.endpoint == endpoint && !existing.state.isCancelled) {
                request = existing
            } else {
                // A changed URL or token must never keep using the previous endpoint's request.
                existing?.cancel()
                val state = RequestState()
                if (cachedEndpoint != endpoint) {
                    cachedBody = null
                    cachedEndpoint = null
                    lastSuccessAtMs = 0L
                }
                val task = FutureTask(Callable { fetch(endpoint, state) })
                request = ActiveRequest(endpoint, state, task)
                inFlight = request
                executor.execute(task)
            }
        }
        return try {
            request.future.get(WAIT_MS, TimeUnit.MILLISECONDS)
        } catch (t: TimeoutException) {
            // Future cancellation interrupts the worker; disconnect also releases a blocked socket.
            request.cancel()
            synchronized(lock) { if (inFlight === request) inFlight = null }
            Log.w(TAG, "snapshot wait timed out; request cancelled")
            staleOrFailure("等待同步超时")
        } catch (t: CancellationException) {
            Log.w(TAG, "snapshot request cancelled")
            staleOrFailure("连接已更新，正在重试")
        } catch (t: InterruptedException) {
            Thread.currentThread().interrupt()
            staleOrFailure("同步已中断")
        } catch (t: Throwable) {
            Log.w(TAG, "snapshot wait failed: ${t.javaClass.simpleName}")
            staleOrFailure("等待同步超时")
        }
    }

    /** Used after a successful approval POST so both views consume the same refreshed snapshot. */
    fun refreshAfterApproval(ctx: Context) {
        snapshot(ctx.applicationContext, force = true)
    }

    private fun fetch(endpoint: ModeEndpoint, state: RequestState): Result {
        try {
            if (!endpoint.isConfigured) return staleOrFailure("未配置连接")
            Log.d(TAG, "snapshot network request")
            val (code, body) = snapshotRequest(endpoint, state::attach)
            if (code !in 200..299 || body.isBlank()) {
                Log.w(TAG, "snapshot failed: HTTP $code")
                return staleOrFailure("HTTP $code")
            }
            val root = JSONObject(body)
            if (root.optJSONArray("tasks") == null) {
                Log.w(TAG, "snapshot rejected: missing tasks")
                return staleOrFailure("响应缺少任务列表")
            }
            val now = System.currentTimeMillis()
            val result = Result(withMetadata(body, stale = false, now), true, now)
            synchronized(lock) {
                // A timed-out or replaced request must not overwrite a newer successful snapshot.
                if (state.isCancelled || inFlight?.state !== state) {
                    return staleOrFailure("请求已取消")
                }
                cachedBody = body
                cachedEndpoint = endpoint
                lastSuccessAtMs = now
            }
            return result
        } catch (t: Throwable) {
            Log.w(TAG, "snapshot failed: ${t.javaClass.simpleName}")
            return staleOrFailure(t.javaClass.simpleName)
        } finally {
            synchronized(lock) { if (inFlight?.state === state) inFlight = null }
        }
    }

    private fun staleOrFailure(error: String): Result {
        val cached = cachedBody
        val at = lastSuccessAtMs
        return if (cached != null) {
            Result(withMetadata(cached, stale = true, at), false, at, error)
        } else {
            Result(null, false, 0L, error)
        }
    }

    private fun withMetadata(body: String, stale: Boolean, at: Long): String {
        return JSONObject(body)
            .put("nativeStale", stale)
            .put("nativeLastSuccessAt", at)
            .toString()
    }
}
