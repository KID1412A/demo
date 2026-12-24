package com.local.agenttaskobserver

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import kotlin.math.abs

class FloatingOverlayController(private val ctx: Context) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager

    private var mascotView: FloatingMascotView? = null
    private var mascotParams: WindowManager.LayoutParams? = null
    private var quickMenuView: View? = null
    private var latestSummary = OverlayTaskSummary()
    private var appInForeground = false

    fun setAppInForeground(inForeground: Boolean) {
        mainHandler.post {
            if (appInForeground != inForeground) {
                appInForeground = inForeground
                syncVisibilityLocked()
            }
        }
    }

    fun updateSummary(summary: OverlayTaskSummary) {
        mainHandler.post {
            latestSummary = summary
            mascotView?.updateSummary(summary)
            syncVisibilityLocked()
        }
    }

    fun refreshVisibility() {
        mainHandler.post { syncVisibilityLocked() }
    }

    fun destroy() {
        mainHandler.post {
            dismissQuickMenuLocked()
            removeMascotLocked()
        }
    }

    private fun overlayWindowType(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION") WindowManager.LayoutParams.TYPE_PHONE
        }

    private fun syncVisibilityLocked() {
        val now = System.currentTimeMillis()
        val hasPerm = Settings.canDrawOverlays(ctx)
        val shouldShow = FloatingSchedule.shouldShowOverlay(
            enabled = ConfigStore.isOverlayEnabled(ctx),
            hasPermission = hasPerm,
            appInForeground = appInForeground,
            manualHidden = ConfigStore.isOverlayManuallyHidden(ctx),
            hideUntilMs = ConfigStore.overlayHideUntilMs(ctx),
            nowMs = now,
            scheduleEnabled = ConfigStore.isOverlayHideScheduleEnabled(ctx),
            startMinute = ConfigStore.overlayHideStartMinute(ctx),
            endMinute = ConfigStore.overlayHideEndMinute(ctx)
        )
        if (shouldShow) {
            if (mascotView == null) {
                addMascotLocked()
            } else {
                mascotView?.updateSummary(latestSummary)
            }
        } else {
            dismissQuickMenuLocked()
            removeMascotLocked()
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun addMascotLocked() {
        val dm = ctx.resources.displayMetrics
        val saved = ConfigStore.overlayPosition(ctx)
        val initX = saved?.first ?: (dm.widthPixels - dp(104))
        val initY = saved?.second ?: (dm.heightPixels / 3)

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            overlayWindowType(),
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = initX.coerceIn(0, (dm.widthPixels - dp(88)).coerceAtLeast(0))
            y = initY.coerceIn(dp(24), (dm.heightPixels - dp(100)).coerceAtLeast(dp(24)))
        }

        val view = FloatingMascotView(ctx).apply {
            updateSummary(latestSummary)
        }

        val touchSlop = ViewConfiguration.get(ctx).scaledTouchSlop
        val longPressTimeout = ViewConfiguration.getLongPressTimeout().toLong()
        var downRawX = 0f
        var downRawY = 0f
        var startX = 0
        var startY = 0
        var dragging = false
        var longPressed = false

        val longPressRunnable = Runnable {
            if (!dragging) {
                longPressed = true
                showQuickMenuLocked()
            }
        }

        view.setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    dismissQuickMenuLocked()
                    downRawX = event.rawX
                    downRawY = event.rawY
                    startX = params.x
                    startY = params.y
                    dragging = false
                    longPressed = false
                    mainHandler.postDelayed(longPressRunnable, longPressTimeout)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = (event.rawX - downRawX).toInt()
                    val dy = (event.rawY - downRawY).toInt()
                    if (!dragging && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                        dragging = true
                        mainHandler.removeCallbacks(longPressRunnable)
                    }
                    if (dragging) {
                        val metrics = ctx.resources.displayMetrics
                        val maxX = (metrics.widthPixels - v.width).coerceAtLeast(0)
                        val maxY = (metrics.heightPixels - v.height).coerceAtLeast(0)
                        params.x = (startX + dx).coerceIn(0, maxX)
                        params.y = (startY + dy).coerceIn(dp(20), maxY)
                        runCatching { wm.updateViewLayout(v, params) }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    mainHandler.removeCallbacks(longPressRunnable)
                    if (dragging) {
                        val metrics = ctx.resources.displayMetrics
                        val maxX = (metrics.widthPixels - v.width).coerceAtLeast(0)
                        val edgeMargin = dp(6)
                        val midX = params.x + v.width / 2
                        params.x = if (midX < metrics.widthPixels / 2) {
                            edgeMargin
                        } else {
                            (maxX - edgeMargin).coerceAtLeast(0)
                        }
                        runCatching { wm.updateViewLayout(v, params) }
                        ConfigStore.saveOverlayPosition(ctx, params.x, params.y)
                    } else if (!longPressed) {
                        openMainApp()
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    mainHandler.removeCallbacks(longPressRunnable)
                    true
                }
                else -> false
            }
        }

        runCatching {
            wm.addView(view, params)
            mascotView = view
            mascotParams = params
        }
    }

    private fun removeMascotLocked() {
        mascotView?.let { v ->
            runCatching { wm.removeView(v) }
        }
        mascotView = null
        mascotParams = null
    }

    private fun showQuickMenuLocked() {
        dismissQuickMenuLocked()
        val overlay = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.argb(140, 6, 10, 18))
            setPadding(dp(28), dp(28), dp(28), dp(28))
            setOnClickListener { dismissQuickMenuLocked() }
        }

        val card = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(14), dp(16), dp(14))
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#131B2B"))
                setStroke(dp(1), Color.parseColor("#334155"))
                cornerRadius = dp(16).toFloat()
            }
            isClickable = true
        }

        val title = TextView(ctx).apply {
            text = "悬浮机器人快捷操作"
            setTextColor(Color.parseColor("#F8FAFC"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setPadding(dp(6), dp(2), dp(6), dp(10))
        }
        card.addView(title)

        fun addAction(label: String, textColor: String = "#E2E8F0", onClick: () -> Unit) {
            val btn = TextView(ctx).apply {
                text = label
                setTextColor(Color.parseColor(textColor))
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                gravity = Gravity.START or Gravity.CENTER_VERTICAL
                minHeight = dp(48)
                setPadding(dp(12), dp(10), dp(12), dp(10))
                background = GradientDrawable().apply {
                    setColor(Color.parseColor("#1E293B"))
                    cornerRadius = dp(10).toFloat()
                }
                setOnClickListener {
                    dismissQuickMenuLocked()
                    onClick()
                }
            }
            val lp = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply { topMargin = dp(8) }
            card.addView(btn, lp)
        }

        addAction("打开 AgentTaskObserver", "#5CE1E6") { openMainApp() }
        addAction("隐藏 30 分钟") { hideForMinutes(30) }
        addAction("隐藏 1 小时") { hideForMinutes(60) }
        addAction("隐藏 2 小时") { hideForMinutes(120) }
        addAction("自定义隐藏时长…", "#93C5FD") { openCustomHideInApp() }
        addAction("隐藏（需在 App 内重新开启）", "#FACC15") {
            ConfigStore.setOverlayManuallyHidden(ctx, true)
            ConfigStore.setOverlayHideUntilMs(ctx, 0L)
            syncVisibilityLocked()
            Toast.makeText(ctx, "悬浮窗已隐藏，可在 App 内重新开启", Toast.LENGTH_SHORT).show()
        }
        addAction("取消", "#94A3B8") {}

        overlay.addView(
            card,
            LinearLayout.LayoutParams(dp(260), LinearLayout.LayoutParams.WRAP_CONTENT)
        )

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            overlayWindowType(),
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        )

        runCatching {
            wm.addView(overlay, params)
            quickMenuView = overlay
        }
    }

    private fun hideForMinutes(minutes: Int) {
        val until = System.currentTimeMillis() + minutes * 60_000L
        ConfigStore.setOverlayManuallyHidden(ctx, false)
        ConfigStore.setOverlayHideUntilMs(ctx, until)
        syncVisibilityLocked()
        Toast.makeText(ctx, "悬浮窗已隐藏 ${FloatingSchedule.formatDurationMinutes(minutes)}", Toast.LENGTH_SHORT).show()
    }

    private fun dismissQuickMenuLocked() {
        quickMenuView?.let { v ->
            runCatching { wm.removeView(v) }
        }
        quickMenuView = null
    }

    private fun openMainApp() {
        launchMainApp(openCustomHide = false)
    }

    private fun openCustomHideInApp() {
        launchMainApp(openCustomHide = true)
    }

    private fun launchMainApp(openCustomHide: Boolean) {
        val intent = Intent(ctx, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            if (openCustomHide) putExtra(MainActivity.EXTRA_OPEN_CUSTOM_HIDE, true)
        }
        try {
            ctx.startActivity(intent)
            // HyperOS can reject a background activity start without throwing. Verify the outcome.
            mainHandler.postDelayed({
                if (!appInForeground) notifyLaunchFailure("activity_not_foreground", openCustomHide)
            }, 1200)
        } catch (t: Throwable) {
            notifyLaunchFailure(t.javaClass.simpleName, openCustomHide)
        }
    }

    private fun notifyLaunchFailure(reason: String, openCustomHide: Boolean) {
        Log.w("ATO_OVERLAY", "open app blocked: $reason")
        Toast.makeText(ctx, "系统可能拦截了后台跳转，请点击通知进入 App", Toast.LENGTH_LONG).show()

        val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = "ato_overlay_actions"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(channelId, "悬浮窗操作", NotificationManager.IMPORTANCE_HIGH)
            )
        }
        val openIntent = Intent(ctx, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            if (openCustomHide) putExtra(MainActivity.EXTRA_OPEN_CUSTOM_HIDE, true)
        }
        val contentIntent = PendingIntent.getActivity(
            ctx,
            if (openCustomHide) 1202 else 1201,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(ctx, channelId)
        } else {
            @Suppress("DEPRECATION") Notification.Builder(ctx)
        }
        val text = "请点击此通知进入；若仍被拦截，请在系统设置中允许「后台弹出界面」"
        nm.notify(
            if (openCustomHide) 1202 else 1201,
            builder
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("无法直接打开 AgentTaskObserver")
                .setContentText(text)
                .setStyle(Notification.BigTextStyle().bigText(text))
                .setContentIntent(contentIntent)
                .setAutoCancel(true)
                .build()
        )
    }

    private fun dp(v: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), ctx.resources.displayMetrics).toInt()
}
