package com.local.agenttaskobserver

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.ArrayDeque
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** Foreground and monitor share one search. Only the main thread changes the selected endpoint. */
internal object MacReconnect {
    private val main = Handler(Looper.getMainLooper())
    private val workers = ThreadPoolExecutor(3, 3, 30, TimeUnit.SECONDS, ArrayBlockingQueue(12)).apply {
        allowCoreThreadTimeOut(true)
    }
    private var current: Search? = null
    private var retryAt = 0L
    var listener: ((ModeEndpoint?, String) -> Unit)? = null

    fun cancel() {
        current?.stop()
        retryAt = 0L
    }

    fun request(context: Context, manual: String? = null, explicit: Boolean = false) {
        val app = context.applicationContext
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { request(app, manual, explicit) }
            return
        }
        if (ConfigStore.activeMode(app) != AccessMode.PRIVATE) return
        val paired = ConfigStore.endpoint(app, AccessMode.PRIVATE)
        if (!paired.isConfigured) return
        if (!explicit && (current != null || SystemClock.elapsedRealtime() < retryAt)) return
        cancel()
        val search = Search(app, paired, manual)
        current = search
        search.start()
    }

    private class Search(val app: Context, val paired: ModeEndpoint, val manual: String?) {
        @Volatile private var stopped = false
        private val attempts = mutableSetOf<String>()
        private val browser = BonjourBrowser(app) { record ->
            if (current === this) PrivateMac.candidates(record, paired.token).forEach(::probe)
        }
        private var error = "未找到已配对的 Mac。请检查 Wi-Fi 或 VPN，也可以手动输入 IP。"
        private val deadline = Runnable { finish(null) }
        private val discover = Runnable {
            if (current === this) {
                ConfigStore.privateHistory(app).forEach(::probe)
                browser.start()
            }
        }

        fun start() {
            main.postDelayed(deadline, 8000)
            if (manual != null) {
                error = "连接超时，请检查 IP、Mac 私有模式和网络。原地址未变。"
                probe(manual)
            } else {
                probe(paired.baseUrl)
                main.postDelayed(discover, 350)
            }
        }

        private fun probe(raw: String) {
            val address = PrivateMac.address(raw) ?: return
            if (attempts.size >= 12 || !attempts.add(address)) return
            try {
                workers.execute {
                    if (stopped) return@execute
                    val failure = PrivateMac.checkDashboard(address, paired.token) {
                        if (stopped) return@execute
                        ConfigStore.httpGet("$address/api/snapshot", paired.token, 2500)
                    }
                    main.post {
                        if (current !== this) return@post
                        if (failure == null) finish(address) else {
                            if (failure.isNotEmpty()) error = failure
                            if (manual != null) finish(null)
                        }
                    }
                }
            } catch (_: RejectedExecutionException) {
                error = "正在结束上次连接，请稍后重试。"
            }
        }

        fun stop() {
            stopped = true
            current = null
            main.removeCallbacks(deadline)
            main.removeCallbacks(discover)
            browser.stop()
        }

        private fun finish(address: String?) {
            if (current !== this) return
            stop()
            if (address != null) {
                if (!ConfigStore.rememberPrivate(app, paired, address)) return
                retryAt = SystemClock.elapsedRealtime() + 5000
                listener?.invoke(paired.copy(baseUrl = address), "")
            } else {
                if (ConfigStore.endpoint(app) != paired) return
                retryAt = SystemClock.elapsedRealtime() + 30000
                listener?.invoke(null, error)
            }
        }
    }
}

/** Android 8–13 only allows one outstanding resolution. Serialize callbacks on main. */
@Suppress("DEPRECATION")
private class BonjourBrowser(context: Context, val onRecord: (ByteArray) -> Unit) : NsdManager.DiscoveryListener {
    private val main = Handler(Looper.getMainLooper())
    private val manager = context.getSystemService(NsdManager::class.java)
    private val pending = ArrayDeque<NsdServiceInfo>()
    private val seen = mutableSetOf<String>()
    private var active = false
    private var resolving = false

    fun start() {
        val nsd = manager ?: return
        active = true
        runCatching { nsd.discoverServices(PrivateMac.TYPE, NsdManager.PROTOCOL_DNS_SD, this) }
            .onFailure { active = false }
    }

    fun stop() {
        if (!active) return
        active = false
        pending.clear()
        runCatching { manager?.stopServiceDiscovery(this) }
    }

    override fun onServiceFound(info: NsdServiceInfo) {
        main.post {
            if (active && seen.size < 12 && seen.add(info.serviceName)) {
                pending.add(info)
                resolveNext()
            }
        }
    }

    private fun resolveNext() {
        if (!active || resolving || pending.isEmpty()) return
        resolving = true
        val callback = object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, code: Int) = complete(null)
            override fun onServiceResolved(info: NsdServiceInfo) = complete(info.attributes["v1"])
            private fun complete(record: ByteArray?) {
                main.post {
                    resolving = false
                    if (active && record != null) onRecord(record)
                    resolveNext()
                }
            }
        }
        val info = pending.removeFirst()
        runCatching { manager?.resolveService(info, callback) }.onFailure { callback.onResolveFailed(info, -1) }
    }

    override fun onDiscoveryStarted(type: String) = Unit
    override fun onDiscoveryStopped(type: String) = Unit
    override fun onStartDiscoveryFailed(type: String, code: Int) { main.post { stop() } }
    override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
    override fun onServiceLost(info: NsdServiceInfo) = Unit
}
