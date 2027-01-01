package com.local.agenttaskobserver

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.graphics.Typeface
import android.os.Build
import android.os.IBinder
import android.text.SpannableStringBuilder
import android.util.Log
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

class ApprovalMonitorService : Service() {
    companion object {
        private const val CHANNEL_FG = "ato_task_progress_v1"
        private const val CHANNEL_APPROVAL = "ato_approval_alerts"
        private const val FG_NOTIF_ID = 1001
        private const val FG_STOP_ACTION = "com.local.agenttaskobserver.STOP_MONITOR"
        private const val ACTION_SYNC_OVERLAY = "com.local.agenttaskobserver.SYNC_OVERLAY"

        @Volatile
        var running: Boolean = false
            private set

        @Volatile
        private var appInForeground: Boolean = false

        @Volatile
        private var activeOverlay: FloatingOverlayController? = null

        fun setAppInForeground(inForeground: Boolean) {
            appInForeground = inForeground
            activeOverlay?.setAppInForeground(inForeground)
        }

        fun syncOverlay(ctx: Context) {
            activeOverlay?.refreshVisibility()
            if (running) {
                val intent = Intent(ctx, ApprovalMonitorService::class.java).apply {
                    action = ACTION_SYNC_OVERLAY
                }
                runCatching { ctx.startService(intent) }
            }
        }

        fun start(ctx: Context) {
            val intent = Intent(ctx, ApprovalMonitorService::class.java).apply {
                if (running) action = ACTION_SYNC_OVERLAY
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !running) {
                ctx.startForegroundService(intent)
            } else {
                ctx.startService(intent)
            }
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, ApprovalMonitorService::class.java))
        }
    }

    private data class FgState(
        val connected: Boolean,
        val friday: String = "--",
        val catpaw: String = "--",
        val codex: String = "--",
        val running: Int = 0,
        val waiting: Int = 0,
        val done: Int = 0,
        val failed: Int = 0,
        val offlineMsg: String = "",
        val isStale: Boolean = false,
        val lastSuccessAtMs: Long = 0L
    )

    private val scheduler = Executors.newSingleThreadScheduledExecutor()
    private var pollTask: ScheduledFuture<*>? = null
    private val activeNotifIds = mutableMapOf<String, Int>()
    private var lastFgState: FgState? = null
    private var overlayController: FloatingOverlayController? = null

    override fun onCreate() {
        super.onCreate()
        running = true
        ensureChannels()
        overlayController = FloatingOverlayController(this).also {
            it.setAppInForeground(appInForeground)
            activeOverlay = it
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == FG_STOP_ACTION) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (pollTask == null) {
            startForeground(FG_NOTIF_ID, buildForegroundNotification())
            pollTask = scheduler.scheduleWithFixedDelay({ pollOnce() }, 0, 5, TimeUnit.SECONDS)
        }
        overlayController?.refreshVisibility()
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        pollTask?.cancel(true)
        pollTask = null
        scheduler.shutdownNow()
        activeOverlay = null
        overlayController?.destroy()
        overlayController = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_FG, "任务状态进度", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "实时显示当前运行、等待与完成任务进度"
                setShowBadge(true)
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
        )
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_APPROVAL, "Agent 审批提醒", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "当 Mac 端 Agent 需要人工审批时弹出锁屏横幅"
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                enableVibration(true)
            }
        )
    }

    private fun buildForegroundNotification(
        state: FgState = FgState(connected = false, offlineMsg = "正在同步 Mac 看板…")
    ): Notification {
        val openIntent = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_FG)
        } else {
            @Suppress("DEPRECATION") Notification.Builder(this)
        }

        if (state.connected) {
            fun buildSegmented(parts: List<Pair<String, Int>>): SpannableStringBuilder {
                val sb = SpannableStringBuilder()
                parts.forEachIndexed { idx, (label, colorRes) ->
                    if (idx > 0) {
                        val sepStart = sb.length
                        sb.append("  │  ")
                        sb.setSpan(
                            ForegroundColorSpan(getColor(R.color.notif_done_text)),
                            sepStart, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                        )
                    }
                    val start = sb.length
                    sb.append(label)
                    sb.setSpan(
                        ForegroundColorSpan(getColor(colorRes)),
                        start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                    sb.setSpan(
                        StyleSpan(Typeface.BOLD),
                        start, sb.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
                    )
                }
                return sb
            }

            fun compactPct(raw: String): String {
                val m = Regex("""(\d+)(?:\.\d+)?%""").find(raw)
                return if (m != null) "${m.groupValues[1]}%" else raw
            }

            val quotaLine = buildSegmented(
                listOf(
                    "⚡ ${compactPct(state.friday)}" to R.color.notif_friday_text,
                    "🐾 ${compactPct(state.catpaw)}" to R.color.notif_catpaw_text,
                    "⌘ ${compactPct(state.codex)}" to R.color.notif_codex_text
                )
            )

            val taskParts = mutableListOf(
                "● 运行 ${state.running}" to R.color.notif_run_text,
                "● 等待 ${state.waiting}" to R.color.notif_wait_text,
                "● 完成 ${state.done}" to R.color.notif_done_text
            )
            if (state.failed > 0) {
                taskParts.add("● 失败 ${state.failed}" to R.color.notif_fail_text)
            }
            val taskLine = buildSegmented(taskParts)

            builder
                .setContentTitle(quotaLine)
                .setContentText(taskLine)
            if (state.isStale && state.lastSuccessAtMs > 0L) {
                builder.setSubText("旧数据 · 最后同步 ${FloatingSchedule.formatMinute(FloatingSchedule.currentMinuteOfDay(state.lastSuccessAtMs))}")
            }
        } else {
            builder
                .setContentTitle("AgentTaskObserver")
                .setContentText(state.offlineMsg)
        }

        return builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(openIntent)
            .build()
    }

    private fun updateForegroundState(state: FgState) {
        overlayController?.updateSummary(
            OverlayTaskSummary(
                connected = state.connected,
                running = state.running,
                waiting = state.waiting,
                done = state.done,
                failed = state.failed,
                isStale = state.isStale,
                lastSuccessAtMs = state.lastSuccessAtMs
            )
        )
        if (lastFgState == state) return
        lastFgState = state
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(FG_NOTIF_ID, buildForegroundNotification(state))
    }

    private fun extractQuotas(root: JSONObject): Triple<String, String, String> {
        var friday = "--"
        var catpaw = "--"
        var codex = "--"
        val quotas = root.optJSONArray("quotas") ?: return Triple(friday, catpaw, codex)
        for (i in 0 until quotas.length()) {
            val q = quotas.optJSONObject(i) ?: continue
            val ch = q.optString("channel").trim().lowercase()
            val cleaned = q.optString("statusText").trim()
                .replace("剩余", "")
                .replace("已登录", "")
                .replace("本周期", "")
                .replace("·", "")
                .trim()
                .ifEmpty { "--" }
            when (ch) {
                "friday" -> friday = cleaned
                "catpaw" -> catpaw = cleaned
                "codex" -> codex = cleaned
            }
        }
        return Triple(friday, catpaw, codex)
    }

    private fun pollOnce() {
        val result = SnapshotRepository.snapshot(this)
        if (!result.requestSucceeded && ConfigStore.activeMode(this) == AccessMode.PRIVATE) {
            MacReconnect.request(applicationContext)
        }
        val body = result.body
        if (body == null) {
            updateForegroundState(FgState(connected = false, offlineMsg = "未连接 Mac · 等待重连…"))
            return
        }
        try {
            val root = JSONObject(body)
            val tasks = root.optJSONArray("tasks")
            if (tasks == null) {
                updateForegroundState(FgState(connected = false, offlineMsg = "同步响应异常 · 等待重试"))
                return
            }

            var running = 0
            var waiting = 0
            var done = 0
            var failed = 0
            val liveIds = mutableSetOf<String>()
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val mayPublishAlerts = result.requestSucceeded && ConfigStore.isNotifyEnabled(this)

            for (i in 0 until tasks.length()) {
                val task = tasks.optJSONObject(i) ?: continue
                when (task.optString("state")) {
                    "运行中" -> running++
                    "等待确认" -> waiting++
                    "执行失败" -> failed++
                    else -> done++
                }
                if (!mayPublishAlerts) continue
                val tabLabel = task.optString("tabLabel", "Agent")
                val approvals = task.optJSONArray("approvals") ?: continue
                for (j in 0 until approvals.length()) {
                    val req = approvals.optJSONObject(j) ?: continue
                    val reqId = req.optString("id")
                    if (reqId.isBlank()) continue
                    liveIds.add(reqId)
                    if (!activeNotifIds.containsKey(reqId)) {
                        val notifId = (reqId.hashCode() and 0x7fffffff).coerceAtLeast(2000)
                        activeNotifIds[reqId] = notifId
                        val tool = req.optString("tool", "工具操作")
                        val details = req.optString("details", "").replace("\n", " ").take(120)
                        nm.notify(notifId, buildApprovalNotification(notifId, reqId, tabLabel, tool, details))
                    }
                }
            }

            val (friday, catpaw, codex) = extractQuotas(root)
            updateForegroundState(
                FgState(
                    connected = true,
                    friday = friday,
                    catpaw = catpaw,
                    codex = codex,
                    running = running,
                    waiting = waiting,
                    done = done,
                    failed = failed,
                    isStale = !result.requestSucceeded,
                    lastSuccessAtMs = result.lastSuccessAtMs
                )
            )

            // A failed request must not create or dismiss approval notifications from stale data.
            if (result.requestSucceeded) {
                val stale = activeNotifIds.keys.filter { !liveIds.contains(it) }
                for (id in stale) {
                    activeNotifIds.remove(id)?.let { nm.cancel(it) }
                }
            }
        } catch (t: Exception) {
            Log.w("ATO_MONITOR", "snapshot parse failed: ${t.javaClass.simpleName}")
            updateForegroundState(FgState(connected = false, offlineMsg = "同步异常 · 等待重试"))
        }
    }

    private fun buildApprovalNotification(
        notifId: Int, requestId: String, tabLabel: String, tool: String, details: String
    ): Notification {
        val openIntent = PendingIntent.getActivity(
            this, notifId, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        fun actionIntent(choice: String, offset: Int): PendingIntent {
            val intent = Intent(this, ApprovalActionReceiver::class.java).apply {
                action = ApprovalActionReceiver.ACTION_APPROVE
                putExtra(ApprovalActionReceiver.EXTRA_REQUEST_ID, requestId)
                putExtra(ApprovalActionReceiver.EXTRA_CHOICE, choice)
                putExtra(ApprovalActionReceiver.EXTRA_NOTIF_ID, notifId)
            }
            return PendingIntent.getBroadcast(
                this, notifId + offset, intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_APPROVAL)
        } else {
            @Suppress("DEPRECATION") Notification.Builder(this)
        }
        val allowAction = Notification.Action.Builder(null, "允许本次", actionIntent("allow", 1)).build()
        val denyAction = Notification.Action.Builder(null, "拒绝", actionIntent("deny", 2)).build()

        return builder
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("⏸ 需要审批：$tool")
            .setContentText("$tabLabel · $details")
            .setStyle(Notification.BigTextStyle().bigText("$tabLabel\n$details"))
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setContentIntent(openIntent)
            .addAction(allowAction)
            .addAction(denyAction)
            .build()
    }
}
