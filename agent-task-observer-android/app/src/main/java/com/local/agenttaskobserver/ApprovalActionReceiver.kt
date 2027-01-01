package com.local.agenttaskobserver

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.widget.Toast
import org.json.JSONObject
import java.util.concurrent.Executors

class ApprovalActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_APPROVE = "com.local.agenttaskobserver.ACTION_APPROVE"
        const val EXTRA_REQUEST_ID = "request_id"
        const val EXTRA_CHOICE = "choice"
        const val EXTRA_NOTIF_ID = "notif_id"
        private val executor = Executors.newSingleThreadExecutor()
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_APPROVE) return
        val requestId = intent.getStringExtra(EXTRA_REQUEST_ID) ?: return
        val choice = intent.getStringExtra(EXTRA_CHOICE) ?: return
        val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, -1)
        val pending = goAsync()
        val appCtx = context.applicationContext

        executor.execute {
            try {
                val mode = ConfigStore.activeMode(appCtx)
                val ep = ConfigStore.endpoint(appCtx, mode)
                if (!ep.isConfigured) return@execute
                if (mode == AccessMode.PRIVATE) PrivateMac.verify(ep.baseUrl, ep.token)
                val payload = JSONObject()
                    .put("requestId", requestId)
                    .put("choice", choice)
                    .toString()
                val (code, _) = ConfigStore.httpPostJson(ep.apiUrl("/api/approve"), ep.token, payload)
                val ok = code in 200..299
                if (ok && notifId != -1) {
                    val nm = appCtx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    nm.cancel(notifId)
                }
                if (ok) SnapshotRepository.refreshAfterApproval(appCtx)
                val label = if (choice == "allow") "已允许本次操作" else "已拒绝操作"
                Handler(Looper.getMainLooper()).post {
                    Toast.makeText(appCtx, if (ok) label else "审批提交失败，请打开 App 处理", Toast.LENGTH_SHORT).show()
                }
            } catch (_: Exception) {
                Handler(Looper.getMainLooper()).post {
                    Toast.makeText(appCtx, "网络异常，请打开 App 处理", Toast.LENGTH_SHORT).show()
                }
            } finally {
                pending.finish()
            }
        }
    }
}
