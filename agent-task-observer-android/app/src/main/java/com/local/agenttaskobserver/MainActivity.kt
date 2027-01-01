package com.local.agenttaskobserver

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.webkit.WebResourceResponse
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Spinner
import android.widget.TextView
import android.widget.Toast
import java.io.ByteArrayInputStream

class MainActivity : Activity() {
    companion object {
        const val EXTRA_OPEN_CUSTOM_HIDE = "open_custom_hide_dialog"
        private const val REQ_SCAN_QR = 301
    }

    private lateinit var webView: WebView
    private lateinit var privateBtn: TextView
    private lateinit var publicBtn: TextView
    private lateinit var usbBtn: TextView
    private lateinit var overlayBtn: TextView
    private lateinit var emptyView: LinearLayout
    private lateinit var emptyTitle: TextView
    private lateinit var emptyHint: TextView
    private lateinit var findMac: Button
    private lateinit var enterIp: Button
    private lateinit var scanNowBtn: Button
    private lateinit var configNowBtn: Button
    @Volatile private var dashboard: ModeEndpoint? = null
    private val reconnectResult: (ModeEndpoint?, String) -> Unit = { endpoint, error ->
        if (endpoint != null) {
            loadDashboard(endpoint)
            syncMonitorService()
        } else {
            showEmpty("无法连接到 Mac", error)
        }
    }
    private val retryPrivate = Runnable {
        if (emptyView.visibility == View.VISIBLE && ConfigStore.activeMode(this) == AccessMode.PRIVATE) {
            MacReconnect.request(this)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.statusBarColor = Color.parseColor("#0c1018")
        window.navigationBarColor = Color.parseColor("#0c1018")

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0c1018"))
            fitsSystemWindows = true
        }

        // Top compact mode-switcher bar (Private / Public + Settings)
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setBackgroundColor(Color.parseColor("#111723"))
        }

        val switcher = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = pillBg("#1a2232", "#2c374c")
            setPadding(dp(3), dp(3), dp(3), dp(3))
        }
        privateBtn = makeModeTab(AccessMode.PRIVATE)
        publicBtn = makeModeTab(AccessMode.PUBLIC)
        usbBtn = makeModeTab(AccessMode.USB)
        switcher.addView(privateBtn)
        switcher.addView(publicBtn)
        switcher.addView(usbBtn)
        topBar.addView(switcher)

        val spacer = View(this)
        topBar.addView(spacer, LinearLayout.LayoutParams(0, 1, 1f))

        overlayBtn = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            setOnClickListener { showOverlayDialog() }
        }
        val overlayLp = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { marginEnd = dp(8) }
        topBar.addView(overlayBtn, overlayLp)

        val settingsBtn = TextView(this).apply {
            text = "配置"
            setTextColor(Color.parseColor("#e5ecf8"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setPadding(dp(12), dp(6), dp(12), dp(6))
            background = pillBg("#1c2436", "#354159")
            setOnClickListener { showSettingsDialog() }
        }
        topBar.addView(settingsBtn)
        root.addView(topBar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        // Unconfigured / error state
        emptyView = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(dp(28), dp(40), dp(28), dp(40))
            visibility = View.GONE
        }
        emptyTitle = TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            gravity = Gravity.CENTER
        }
        emptyHint = TextView(this).apply {
            setTextColor(Color.parseColor("#9aa8bf"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
            setPadding(0, dp(8), 0, dp(18))
        }
        findMac = Button(this).apply {
            text = "重新查找 Mac"
            background = pillBg("#5ce1e6", "#5ce1e6")
            setTextColor(Color.parseColor("#081418"))
            minHeight = dp(48)
            setOnClickListener { searchPrivate() }
        }
        enterIp = Button(this).apply {
            text = "手动输入 IP"
            minHeight = dp(48)
            setOnClickListener { promptForIp() }
        }
        scanNowBtn = Button(this).apply {
            text = "扫码配对（推荐）"
            setOnClickListener { startQrScan() }
        }
        configNowBtn = Button(this).apply {
            text = "手动配置地址与令牌"
            setOnClickListener { showSettingsDialog() }
        }
        emptyView.addView(emptyTitle)
        emptyView.addView(emptyHint)
        emptyView.addView(findMac, LinearLayout.LayoutParams(dp(236), dp(48)))
        emptyView.addView(enterIp, LinearLayout.LayoutParams(dp(236), dp(48)).apply { topMargin = dp(10) })
        emptyView.addView(scanNowBtn)
        emptyView.addView(configNowBtn)
        root.addView(emptyView, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))

        // Main WebView hosting Mac's web.html
        webView = WebView(this).apply {
            setBackgroundColor(Color.parseColor("#0c1018"))
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.cacheMode = WebSettings.LOAD_NO_CACHE
            addJavascriptInterface(DashboardBridge(), "AndroidDashboard")
            webChromeClient = WebChromeClient()
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                    val url = request?.url ?: return true
                    return !url.toString().startsWith(dashboard?.webUrl() ?: return true)
                }

                override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse? {
                    if (request?.method == "GET" && request.url?.path == "/api/snapshot") {
                        val result = dashboardSnapshot()
                        val body = result?.body
                        return if (body != null) {
                            jsonResponse(200, "OK", body)
                        } else {
                            jsonResponse(503, "Service Unavailable", "{\"error\":\"offline\"}")
                        }
                    }
                    return super.shouldInterceptRequest(view, request)
                }

                override fun onPageFinished(view: WebView?, url: String?) {
                    super.onPageFinished(view, url)
                    if (url != null && url == dashboard?.webUrl()) {
                        view?.clearHistory()
                        view?.let { installNativeDashboardBridge(it) }
                    }
                }

                override fun onReceivedError(view: WebView?, request: WebResourceRequest?, error: WebResourceError?) {
                    if (request?.isForMainFrame == true && request.url.toString() == dashboard?.webUrl()) {
                        if (ConfigStore.activeMode(this@MainActivity) == AccessMode.PRIVATE) {
                            showEmpty("连接已断开", "正在尝试重新连接，也可以手动输入 IP。")
                            MacReconnect.request(this@MainActivity)
                            return
                        }
                        showEmpty(
                            "无法连接到 Mac 看板",
                            "当前模式：${ConfigStore.activeMode(this@MainActivity).label}\n请检查 Wi-Fi / 公司 VPN 或在右上角「配置」中更新地址。"
                        )
                    }
                }
            }
        }
        root.addView(webView, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        setContentView(root)

        MacReconnect.listener = reconnectResult
        requestNotificationPermissionIfNeeded()
        applyBootstrapIntent(intent)
        refreshModeUIAndLoad()
        updateOverlayButtonUI()
        syncMonitorService()
        handleShortcutIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        ApprovalMonitorService.setAppInForeground(true)
        updateOverlayButtonUI()
        syncMonitorService()
    }

    override fun onDestroy() {
        if (MacReconnect.listener === reconnectResult) MacReconnect.listener = null
        emptyView.removeCallbacks(retryPrivate)
        dashboard = null
        webView.destroy()
        super.onDestroy()
    }

    override fun onPause() {
        super.onPause()
        ApprovalMonitorService.setAppInForeground(false)
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (applyBootstrapIntent(intent)) {
            refreshModeUIAndLoad()
            syncMonitorService()
        }
        handleShortcutIntent(intent)
    }

    private fun handleShortcutIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(EXTRA_OPEN_CUSTOM_HIDE, false) == true) {
            intent.removeExtra(EXTRA_OPEN_CUSTOM_HIDE)
            showCustomHideDurationDialog()
        }
    }

    private fun applyBootstrapIntent(intent: android.content.Intent?): Boolean {
        val url = intent?.getStringExtra("bootstrap_url")?.trim().orEmpty()
        val token = intent?.getStringExtra("bootstrap_token")?.trim().orEmpty()
        if (url.isEmpty() || token.isEmpty()) return false
        val modeRaw = intent?.getStringExtra("bootstrap_mode")
        val mode = AccessMode.values().firstOrNull { it.key == modeRaw } ?: AccessMode.PRIVATE
        ConfigStore.saveEndpoint(this, mode, url, token)
        ConfigStore.setActiveMode(this, mode)
        return true
    }

    private fun makeModeTab(mode: AccessMode): TextView = TextView(this).apply {
        text = mode.label
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        setPadding(dp(9), dp(5), dp(9), dp(5))
        setOnClickListener {
            if (ConfigStore.activeMode(this@MainActivity) != mode) {
                ConfigStore.setActiveMode(this@MainActivity, mode)
                refreshModeUIAndLoad()
                syncMonitorService()
            }
        }
    }

    private fun refreshModeUIAndLoad() {
        MacReconnect.cancel()
        val mode = ConfigStore.activeMode(this)
        styleTab(privateBtn, mode == AccessMode.PRIVATE)
        styleTab(publicBtn, mode == AccessMode.PUBLIC)
        styleTab(usbBtn, mode == AccessMode.USB)

        val ep = ConfigStore.endpoint(this, mode)
        if (!ep.isConfigured) {
            val hint = if (mode == AccessMode.USB) {
                "已内置地址 http://127.0.0.1:17865，尚无访问令牌。\n连接数据线并执行 adb reverse 后，点下方「扫码配对」或手动填入令牌。"
            } else {
                "${mode.subtitle}\n在 Mac 面板菜单点「显示手机配对二维码」，再点下方「扫码配对」即可自动完成配置。"
            }
            showEmpty("${mode.label}模式尚未配置", hint)
            return
        }
        if (mode == AccessMode.PRIVATE) searchPrivate() else loadDashboard(ep)
    }

    private fun loadDashboard(ep: ModeEndpoint) {
        emptyView.removeCallbacks(retryPrivate)
        dashboard = ep
        emptyView.visibility = View.GONE
        webView.visibility = View.VISIBLE
        webView.loadUrl(ep.webUrl())
    }

    private fun showEmpty(title: String, hint: String) {
        emptyView.removeCallbacks(retryPrivate)
        if (dashboard != null) {
            dashboard = null
            webView.stopLoading()
            webView.loadUrl("about:blank")
        }
        val paired = ConfigStore.activeMode(this) == AccessMode.PRIVATE && ConfigStore.endpoint(this).isConfigured
        findMac.visibility = if (paired) View.VISIBLE else View.GONE
        findMac.isEnabled = true
        enterIp.visibility = findMac.visibility
        scanNowBtn.visibility = if (paired) View.GONE else View.VISIBLE
        configNowBtn.visibility = scanNowBtn.visibility
        emptyTitle.text = title
        emptyHint.text = hint
        webView.visibility = View.GONE
        emptyView.visibility = View.VISIBLE
        if (paired) emptyView.postDelayed(retryPrivate, 31000)
    }

    private fun searchPrivate(address: String? = null) {
        val target = address ?: ConfigStore.endpoint(this).baseUrl
        showEmpty(if (address == null) "正在查找已配对的 Mac…" else "正在验证 Mac…", target)
        findMac.isEnabled = false
        MacReconnect.request(this, manual = address, explicit = true)
    }

    private fun promptForIp() {
        val input = EditText(this).apply {
            hint = "例如 192.0.2.10"
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            setSingleLine()
        }
        val box = LinearLayout(this).apply {
            setPadding(dp(20), dp(4), dp(20), 0)
            addView(input, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(56)))
        }
        val dialog = AlertDialog.Builder(this)
            .setTitle("输入 Mac 的 IP 地址")
            .setMessage("可使用 Wi-Fi 或 VPN 地址，默认端口 17865。验证成功后才会替换原地址。")
            .setView(box).setNegativeButton("取消", null).setPositiveButton("验证并连接", null).show()
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
            val address = PrivateMac.address(input.text.toString())
            if (address == null) {
                input.error = "请输入有效的 IPv4 地址，可选填端口"
                return@setOnClickListener
            }
            dialog.dismiss()
            if (ConfigStore.activeMode(this) == AccessMode.PRIVATE) searchPrivate(address)
        }
    }

    private fun dashboardSnapshot(): SnapshotRepository.Result? {
        val shown = dashboard ?: return null
        if (shown != ConfigStore.endpoint(applicationContext)) return null
        val result = SnapshotRepository.snapshot(applicationContext)
        if (!result.requestSucceeded && ConfigStore.activeMode(applicationContext) == AccessMode.PRIVATE) {
            MacReconnect.request(applicationContext)
        }
        return result.takeIf { dashboard == shown }
    }

    private fun styleTab(tv: TextView, active: Boolean) {
        tv.setTextColor(if (active) Color.parseColor("#081418") else Color.parseColor("#9aa8bf"))
        tv.background = if (active) pillBg("#5ce1e6", "#5ce1e6") else null
    }

    private fun showSettingsDialog() {
        val mode = ConfigStore.activeMode(this)
        val current = ConfigStore.endpoint(this, mode)

        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(12), dp(20), dp(4))
        }
        val scanBtn = Button(this).apply {
            text = "扫码配对（扫描 Mac 二维码自动配置）"
        }
        val pasteHint = TextView(this).apply {
            text = "或粘贴 Mac 端拷贝的配对链接（保存时用一次性配对码换取令牌）："
            setPadding(0, dp(8), 0, 0)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        }
        val pasteInput = EditText(this).apply {
            hint = "http://<Mac的IP>:17865/?pair=..."
            inputType = InputType.TYPE_TEXT_VARIATION_URI
        }
        val urlLabel = TextView(this).apply {
            text = "服务地址（${mode.label} · ${mode.subtitle}）"
            setPadding(0, dp(10), 0, 0)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        }
        val urlInput = EditText(this).apply {
            setText(current.baseUrl)
            hint = when (mode) {
                AccessMode.USB -> "http://127.0.0.1:17865"
                AccessMode.PRIVATE -> "http://<Mac的IP>:17865"
                AccessMode.PUBLIC -> "https://your-mac.ts.net"
            }
            inputType = InputType.TYPE_TEXT_VARIATION_URI
        }
        val tokenLabel = TextView(this).apply {
            text = "访问令牌（Token）"
            setPadding(0, dp(10), 0, 0)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
        }
        val tokenInput = EditText(this).apply {
            setText(current.token)
            hint = "32 位令牌"
            inputType = InputType.TYPE_CLASS_TEXT
        }
        val notifyCheck = CheckBox(this).apply {
            text = "开启后台锁屏审批通知（每 5 秒检查）"
            isChecked = ConfigStore.isNotifyEnabled(this@MainActivity)
            setPadding(0, dp(10), 0, 0)
        }

        box.addView(scanBtn)
        box.addView(pasteHint)
        box.addView(pasteInput)
        box.addView(urlLabel)
        box.addView(urlInput)
        box.addView(tokenLabel)
        box.addView(tokenInput)
        box.addView(notifyCheck)

        val dialog = AlertDialog.Builder(this)
            .setTitle("配置 ${mode.label}模式")
            .setView(box)
            .setPositiveButton("保存并连接") { _, _ ->
                var u = urlInput.text.toString().trim()
                var t = tokenInput.text.toString().trim()
                val notifyEnabled = notifyCheck.isChecked
                val pasted = pasteInput.text.toString().trim()
                val link = if (pasted.isNotEmpty()) ConfigStore.parsePastedLink(pasted) else null
                if (link != null) {
                    u = link.baseUrl
                    if (link.token.isNotEmpty()) t = link.token
                    if (link.pairCode.isNotEmpty()) {
                        Thread {
                            val res = ConfigStore.exchangePairCode(link.baseUrl, link.pairCode)
                            runOnUiThread {
                                val exchanged = res.token
                                if (exchanged.isNullOrEmpty()) {
                                    Toast.makeText(this, pairErrorMessage(link.baseUrl, res, fromScan = false), Toast.LENGTH_LONG).show()
                                } else {
                                    saveEndpointAndReload(mode, u, exchanged, notifyEnabled)
                                }
                            }
                        }.start()
                        return@setPositiveButton
                    }
                }
                if (mode == AccessMode.PRIVATE && current.isConfigured && t == current.token) {
                    val address = PrivateMac.address(u)
                    if (address == null) {
                        Toast.makeText(this, "请输入有效的 Mac IP 地址", Toast.LENGTH_SHORT).show()
                    } else {
                        ConfigStore.setNotifyEnabled(this, notifyEnabled)
                        searchPrivate(address)
                    }
                } else {
                    saveEndpointAndReload(mode, u, t, notifyEnabled)
                }
            }
            .setNeutralButton("轮换令牌") { _, _ ->
                val u = urlInput.text.toString().trim()
                val t = tokenInput.text.toString().trim()
                val notifyEnabled = notifyCheck.isChecked
                if (u.isEmpty() || t.isEmpty()) {
                    Toast.makeText(this, "请先配置有效的服务地址和令牌", Toast.LENGTH_SHORT).show()
                    return@setNeutralButton
                }
                confirmRotateToken(mode, u, t, notifyEnabled)
            }
            .setNegativeButton("取消", null)
            .create()
        scanBtn.setOnClickListener {
            dialog.dismiss()
            startQrScan()
        }
        dialog.show()
    }

    private fun startQrScan() {
        @Suppress("DEPRECATION")
        startActivityForResult(Intent(this, QrScanActivity::class.java), REQ_SCAN_QR)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_SCAN_QR || resultCode != RESULT_OK) return
        val raw = data?.getStringExtra(QrScanActivity.EXTRA_QR_RESULT)?.trim().orEmpty()
        val link = ConfigStore.parsePastedLink(raw)
        if (link == null || (link.pairCode.isEmpty() && link.token.isEmpty())) {
            Toast.makeText(this, "未识别到有效的配对二维码", Toast.LENGTH_SHORT).show()
            return
        }
        val targetMode = ConfigStore.inferMode(link.baseUrl)
        val notifyEnabled = ConfigStore.isNotifyEnabled(this)
        if (link.pairCode.isNotEmpty()) {
            Toast.makeText(this, "正在向 Mac 换取令牌…", Toast.LENGTH_SHORT).show()
            Thread {
                val res = ConfigStore.exchangePairCode(link.baseUrl, link.pairCode)
                runOnUiThread {
                    val exchanged = res.token
                    if (exchanged.isNullOrEmpty()) {
                        Toast.makeText(this, pairErrorMessage(link.baseUrl, res, fromScan = true), Toast.LENGTH_LONG).show()
                    } else {
                        ConfigStore.setActiveMode(this, targetMode)
                        ConfigStore.saveEndpointSync(applicationContext, targetMode, link.baseUrl, exchanged)
                        ConfigStore.setNotifyEnabled(applicationContext, notifyEnabled)
                        Thread { SnapshotRepository.snapshot(applicationContext, force = true) }.start()
                        Toast.makeText(this, "已扫码配对并切换到「${targetMode.label}」模式", Toast.LENGTH_SHORT).show()
                        refreshModeUIAndLoad()
                        syncMonitorService()
                    }
                }
            }.start()
        } else {
            ConfigStore.setActiveMode(this, targetMode)
            ConfigStore.saveEndpointSync(applicationContext, targetMode, link.baseUrl, link.token)
            ConfigStore.setNotifyEnabled(applicationContext, notifyEnabled)
            Toast.makeText(this, "已扫码配置「${targetMode.label}」模式", Toast.LENGTH_SHORT).show()
            refreshModeUIAndLoad()
            syncMonitorService()
        }
    }

    private fun pairErrorMessage(baseUrl: String, res: PairExchangeResult, fromScan: Boolean): String {
        return when {
            res.networkError != null -> "无法连接到 $baseUrl（${res.networkError}），请检查 Wi-Fi / 公司 VPN 或确认 Mac 端已开启对应模式"
            res.httpCode == 401 -> if (fromScan) "配对码无效或已过期，请在 Mac 端重新打开二维码" else "配对码无效或已过期，请重新从 Mac 端拷贝"
            res.httpCode > 0 -> "配对失败（HTTP ${res.httpCode}），请重试"
            else -> "配对失败，服务端未返回有效令牌"
        }
    }

    private fun confirmRotateToken(mode: AccessMode, baseUrl: String, currentToken: String, notifyEnabled: Boolean) {
        AlertDialog.Builder(this)
            .setTitle("轮换访问令牌")
            .setMessage("将向 Mac 请求生成新令牌并自动保存到「${mode.label}」。确认生效后旧令牌立即失效。")
            .setPositiveButton("确认轮换") { _, _ ->
                Thread {
                    val result = runCatching {
                        if (mode == AccessMode.PRIVATE) PrivateMac.verify(baseUrl, currentToken)
                        ConfigStore.rotateToken(baseUrl, currentToken)
                    }
                    val pair = result.getOrNull()
                    if (pair == null) {
                        runOnUiThread {
                            Toast.makeText(this, "轮换失败：无法连接 Mac，当前令牌未修改", Toast.LENGTH_SHORT).show()
                        }
                        return@Thread
                    }
                    val (code, freshToken) = pair
                    if (code !in 200..299 || freshToken.isNullOrEmpty()) {
                        val msg = if (code == 401) {
                            "当前令牌无效或已过期，请从 Mac 重新拷贝配对链接"
                        } else {
                            "轮换失败（HTTP $code），当前令牌未修改"
                        }
                        runOnUiThread { Toast.makeText(this, msg, Toast.LENGTH_SHORT).show() }
                        return@Thread
                    }
                    val saved = ConfigStore.saveEndpointSync(applicationContext, mode, baseUrl, freshToken)
                    ConfigStore.setNotifyEnabled(applicationContext, notifyEnabled)
                    // Force one snapshot with the new token so Mac immediately revokes the grace old token.
                    val snap = SnapshotRepository.snapshot(applicationContext, force = true)
                    runOnUiThread {
                        val msg = if (!saved) {
                            "新令牌已生成但本地写入异常，请检查配置"
                        } else if (snap.requestSucceeded) {
                            "令牌已轮换并同步生效"
                        } else {
                            "令牌已保存，正在重新同步看板"
                        }
                        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
                        refreshModeUIAndLoad()
                        syncMonitorService()
                    }
                }.start()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun saveEndpointAndReload(mode: AccessMode, baseUrl: String, token: String, notifyEnabled: Boolean) {
        ConfigStore.saveEndpoint(this, mode, baseUrl, token)
        ConfigStore.setNotifyEnabled(this, notifyEnabled)
        Toast.makeText(this, "已保存 ${mode.label} 配置", Toast.LENGTH_SHORT).show()
        refreshModeUIAndLoad()
        syncMonitorService()
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 101)
        }
    }

    private fun updateOverlayButtonUI() {
        val enabled = ConfigStore.isOverlayEnabled(this)
        val hasPerm = Settings.canDrawOverlays(this)
        val now = System.currentTimeMillis()
        val manualHidden = ConfigStore.isOverlayManuallyHidden(this)
        val hideUntil = ConfigStore.overlayHideUntilMs(this)
        val inSchedule = ConfigStore.isOverlayHideScheduleEnabled(this) &&
            FloatingSchedule.isWithinDailyRange(
                ConfigStore.overlayHideStartMinute(this),
                ConfigStore.overlayHideEndMinute(this),
                FloatingSchedule.currentMinuteOfDay(now)
            )
        when {
            !enabled -> {
                overlayBtn.text = "悬浮：关"
                overlayBtn.setTextColor(Color.parseColor("#9aa8bf"))
                overlayBtn.background = pillBg("#1c2436", "#354159")
            }
            !hasPerm -> {
                overlayBtn.text = "悬浮：待授权"
                overlayBtn.setTextColor(Color.parseColor("#facc15"))
                overlayBtn.background = pillBg("#2b2109", "#8a6814")
            }
            manualHidden || hideUntil > now || inSchedule -> {
                overlayBtn.text = "悬浮：隐藏中"
                overlayBtn.setTextColor(Color.parseColor("#facc15"))
                overlayBtn.background = pillBg("#2b2109", "#8a6814")
            }
            else -> {
                overlayBtn.text = "悬浮：开"
                overlayBtn.setTextColor(Color.parseColor("#38db7b"))
                overlayBtn.background = pillBg("#10291c", "#266e46")
            }
        }
    }

    private fun openOverlayPermissionSettings() {
        val intent = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:$packageName")
        )
        runCatching { startActivity(intent) }
            .onFailure { Toast.makeText(this, "请在系统设置中开启「显示在其他应用上层」权限", Toast.LENGTH_LONG).show() }
    }

    private fun showOverlayDialog() {
        val now = System.currentTimeMillis()
        val hasPerm = Settings.canDrawOverlays(this)
        val enabled = ConfigStore.isOverlayEnabled(this)
        val manualHidden = ConfigStore.isOverlayManuallyHidden(this)
        val hideUntil = ConfigStore.overlayHideUntilMs(this)
        val schedEnabled = ConfigStore.isOverlayHideScheduleEnabled(this)
        val startMin = ConfigStore.overlayHideStartMinute(this)
        val endMin = ConfigStore.overlayHideEndMinute(this)

        val scroll = ScrollView(this)
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(12), dp(20), dp(8))
        }
        scroll.addView(box)

        val statusSummary = buildString {
            append("权限：").append(if (hasPerm) "已授权" else "未授权（需开启「显示在其他应用上层」）")
            if (manualHidden) {
                append("\n状态：已手动隐藏，点击下方「立即显示悬浮窗」可恢复。")
            } else if (hideUntil > now) {
                val minsLeft = ((hideUntil - now) / 60_000L).coerceAtLeast(1L)
                append("\n状态：临时隐藏中（约剩余 $minsLeft 分钟）。")
            } else if (schedEnabled && FloatingSchedule.isWithinDailyRange(startMin, endMin, FloatingSchedule.currentMinuteOfDay(now))) {
                append("\n状态：当前处于每日隐藏时段（${FloatingSchedule.rangeLabel(startMin, endMin)}）。")
            } else if (enabled && hasPerm) {
                append("\n状态：已开启（切出本 App 后自动显示小机器人悬浮窗，长按可快速隐藏）。")
            }
        }
        val statusTv = TextView(this).apply {
            text = statusSummary
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setPadding(0, 0, 0, dp(10))
        }
        box.addView(statusTv)

        if (!hasPerm) {
            val permBtn = Button(this).apply {
                text = "前往开启悬浮窗权限"
                setOnClickListener { openOverlayPermissionSettings() }
            }
            box.addView(permBtn)
        }

        val enableCheck = CheckBox(this).apply {
            text = "开启小机器人悬浮窗（点击可跳回 App）"
            isChecked = enabled
            setPadding(0, dp(6), 0, dp(6))
        }
        box.addView(enableCheck)

        val tempTitle = TextView(this).apply {
            text = "临时隐藏："
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setPadding(0, dp(10), 0, dp(4))
        }
        box.addView(tempTitle)

        var pendingHideUntilMs = hideUntil
        var pendingManualHidden = manualHidden
        val tempHint = TextView(this).apply {
            text = when {
                pendingManualHidden -> "当前：手动隐藏（勾选上方并点「立即显示」可恢复）"
                pendingHideUntilMs > now -> "当前：隐藏至 ${FloatingSchedule.formatMinute(FloatingSchedule.currentMinuteOfDay(pendingHideUntilMs))}"
                else -> "当前：未设置临时隐藏"
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, 0, 0, dp(6))
        }
        box.addView(tempHint)

        val tempRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        val customInput = EditText(this).apply {
            hint = "自定义时长"
            inputType = InputType.TYPE_CLASS_NUMBER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
        }
        fun addTempBtn(label: String, minutes: Int?) {
            val b = Button(this).apply {
                text = label
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setOnClickListener {
                    customInput.setText("")
                    if (minutes == null) {
                        pendingManualHidden = false
                        pendingHideUntilMs = 0L
                        enableCheck.isChecked = true
                        tempHint.text = "当前：将立即恢复显示"
                    } else {
                        pendingManualHidden = false
                        pendingHideUntilMs = System.currentTimeMillis() + minutes * 60_000L
                        tempHint.text = "当前：将隐藏 ${FloatingSchedule.formatDurationMinutes(minutes)}"
                    }
                }
            }
            tempRow.addView(b, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        addTempBtn("30分", 30)
        addTempBtn("1小时", 60)
        addTempBtn("2小时", 120)
        addTempBtn("立即显示", null)
        box.addView(tempRow)

        val unitAdapter = ArrayAdapter(this, android.R.layout.simple_spinner_item, listOf("分钟", "小时")).apply {
            setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item)
        }
        val unitSpinner = Spinner(this).apply {
            adapter = unitAdapter
            setSelection(0)
        }
        val applyCustomBtn = Button(this).apply {
            text = "设定"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setOnClickListener {
                val mins = FloatingSchedule.parseDurationMinutes(
                    customInput.text.toString(),
                    isHours = unitSpinner.selectedItemPosition == 1
                )
                if (mins == null) {
                    Toast.makeText(this@MainActivity, "请输入大于 0 的整数", Toast.LENGTH_SHORT).show()
                } else {
                    pendingManualHidden = false
                    pendingHideUntilMs = System.currentTimeMillis() + mins * 60_000L
                    customInput.setText("")
                    tempHint.text = "当前：将隐藏 ${FloatingSchedule.formatDurationMinutes(mins)}"
                }
            }
        }
        val customRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(6), 0, 0)
        }
        customRow.addView(customInput, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.2f))
        customRow.addView(unitSpinner, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.9f))
        customRow.addView(applyCustomBtn, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        box.addView(customRow)

        val schedCheck = CheckBox(this).apply {
            text = "在每日固定时间段内自动隐藏（支持跨午夜）"
            isChecked = schedEnabled
            setPadding(0, dp(12), 0, dp(6))
        }
        box.addView(schedCheck)

        val slots = (0 until 1440 step 30).toList()
        val slotLabels = slots.map { FloatingSchedule.formatMinute(it) }
        val adapter = ArrayAdapter(this, android.R.layout.simple_spinner_item, slotLabels).apply {
            setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item)
        }

        val rangeRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val startSpinner = Spinner(this).apply {
            this.adapter = adapter
            setSelection((startMin / 30).coerceIn(0, slots.lastIndex))
        }
        val dash = TextView(this).apply {
            text = " 至 "
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
        }
        val endSpinner = Spinner(this).apply {
            this.adapter = adapter
            setSelection((endMin / 30).coerceIn(0, slots.lastIndex))
        }
        rangeRow.addView(startSpinner, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        rangeRow.addView(dash)
        rangeRow.addView(endSpinner, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        box.addView(rangeRow)

        val dialog = AlertDialog.Builder(this)
            .setTitle("小机器人悬浮窗设置")
            .setView(scroll)
            .setPositiveButton("保存") { _, _ ->
                val rawCustom = customInput.text.toString().trim()
                if (rawCustom.isNotEmpty()) {
                    val mins = FloatingSchedule.parseDurationMinutes(
                        rawCustom,
                        isHours = unitSpinner.selectedItemPosition == 1
                    )
                    if (mins != null) {
                        pendingManualHidden = false
                        pendingHideUntilMs = System.currentTimeMillis() + mins * 60_000L
                    }
                }
                val wantEnable = enableCheck.isChecked
                ConfigStore.setOverlayEnabled(this, wantEnable)
                ConfigStore.setOverlayManuallyHidden(this, pendingManualHidden)
                ConfigStore.setOverlayHideUntilMs(this, pendingHideUntilMs)
                ConfigStore.saveOverlayHideSchedule(
                    this,
                    schedCheck.isChecked,
                    slots[startSpinner.selectedItemPosition],
                    slots[endSpinner.selectedItemPosition]
                )
                updateOverlayButtonUI()
                syncMonitorService()
                if (wantEnable && !Settings.canDrawOverlays(this)) {
                    Toast.makeText(this, "请先授权「显示在其他应用上层」权限", Toast.LENGTH_SHORT).show()
                    openOverlayPermissionSettings()
                } else {
                    Toast.makeText(this, "已保存悬浮窗设置", Toast.LENGTH_SHORT).show()
                }
            }
            .setNeutralButton("立即显示悬浮窗") { _, _ ->
                ConfigStore.showOverlayNow(this)
                updateOverlayButtonUI()
                syncMonitorService()
                if (!Settings.canDrawOverlays(this)) {
                    Toast.makeText(this, "请先授权「显示在其他应用上层」权限", Toast.LENGTH_SHORT).show()
                    openOverlayPermissionSettings()
                } else {
                    Toast.makeText(this, "已开启悬浮窗，切出本 App 后即刻显示", Toast.LENGTH_SHORT).show()
                }
            }
            .setNegativeButton("取消", null)
            .create()
        dialog.show()
    }

    private fun showCustomHideDurationDialog() {
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(12), dp(20), dp(8))
        }
        val hintTv = TextView(this).apply {
            text = "输入希望隐藏小机器人悬浮窗的时长（最长 7 天）："
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            setPadding(0, 0, 0, dp(10))
        }
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val numInput = EditText(this).apply {
            this.hint = "例如 45"
            inputType = InputType.TYPE_CLASS_NUMBER
        }
        val unitAdapter = ArrayAdapter(this, android.R.layout.simple_spinner_item, listOf("分钟", "小时")).apply {
            setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item)
        }
        val unitSpinner = Spinner(this).apply {
            adapter = unitAdapter
            setSelection(0)
        }
        row.addView(numInput, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1.3f))
        row.addView(unitSpinner, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 0.9f))
        box.addView(hintTv)
        box.addView(row)

        AlertDialog.Builder(this)
            .setTitle("自定义隐藏时长")
            .setView(box)
            .setPositiveButton("确定隐藏") { _, _ ->
                val mins = FloatingSchedule.parseDurationMinutes(
                    numInput.text.toString(),
                    isHours = unitSpinner.selectedItemPosition == 1
                )
                if (mins == null) {
                    Toast.makeText(this, "请输入大于 0 的整数", Toast.LENGTH_SHORT).show()
                } else {
                    ConfigStore.setOverlayManuallyHidden(this, false)
                    ConfigStore.setOverlayHideUntilMs(this, System.currentTimeMillis() + mins * 60_000L)
                    updateOverlayButtonUI()
                    syncMonitorService()
                    Toast.makeText(
                        this,
                        "悬浮窗已隐藏 ${FloatingSchedule.formatDurationMinutes(mins)}",
                        Toast.LENGTH_SHORT
                    ).show()
                }
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun syncMonitorService() {
        val ep = ConfigStore.endpoint(this)
        val needService = (ConfigStore.isNotifyEnabled(this) || ConfigStore.isOverlayEnabled(this)) && ep.isConfigured
        if (needService) {
            ApprovalMonitorService.start(this)
            ApprovalMonitorService.syncOverlay(this)
        } else {
            ApprovalMonitorService.stop(this)
        }
    }

    override fun onBackPressed() {
        if (webView.visibility == View.VISIBLE && webView.canGoBack()) {
            webView.goBack()
        } else {
            super.onBackPressed()
        }
    }

    private inner class DashboardBridge {
        @JavascriptInterface
        fun getToken(): String = dashboard?.token.orEmpty()

        @JavascriptInterface
        fun getSnapshot(): String? = dashboardSnapshot()?.body

        @JavascriptInterface
        fun onApprovalSubmitted() {
            SnapshotRepository.refreshAfterApproval(applicationContext)
        }
    }

    private fun installNativeDashboardBridge(view: WebView) {
        val script = """
            (function() {
              if (!window.AndroidDashboard) return;
              window.__atoApplySnapshotMeta = function(stale, at) {
                if (!(at > 0)) return;
                lastSyncAt = new Date(at);
                $('connDot').classList.toggle('off', !!stale);
                $('syncTime').textContent = (stale ? '旧数据 · ' : '已同步 ') + fmtTime(lastSyncAt);
                if (stale) {
                  $('offlineText').textContent = '本次同步失败 · 当前显示 ' + fmtTime(lastSyncAt) + ' 的旧数据';
                  $('offlineBanner').classList.add('show');
                } else {
                  $('offlineBanner').classList.remove('show');
                }
              };
              if (window.__atoNativeBridgeInstalled) return;
              window.__atoNativeBridgeInstalled = true;
              const originalFetch = window.fetch;
              window.fetch = function(input, init) {
                const url = typeof input === 'string' ? input : (input && input.url) || '';
                const method = (init && init.method) || (input && input.method) || 'GET';
                if (method.toUpperCase() === 'GET' && url.indexOf('/api/snapshot') >= 0) {
                  try {
                    const raw = AndroidDashboard.getSnapshot();
                    if (!raw) return Promise.reject(new Error('offline'));
                    const data = JSON.parse(raw);
                    window.__atoSnapshotMeta = { stale: data.nativeStale === true, at: data.nativeLastSuccessAt || 0 };
                    return Promise.resolve(new Response(raw, { status: 200, headers: { 'Content-Type': 'application/json' } }));
                  } catch (e) {
                    return Promise.reject(e);
                  }
                }
                return originalFetch.apply(this, arguments);
              };
              const originalFetchSnapshot = window.fetchSnapshot;
              window.fetchSnapshot = async function() {
                await originalFetchSnapshot.apply(this, arguments);
                const meta = window.__atoSnapshotMeta;
                if (meta) window.__atoApplySnapshotMeta(meta.stale, meta.at);
              };
            })();
            if (window.fetchSnapshot) window.fetchSnapshot(true);
        """.trimIndent()
        view.evaluateJavascript(script, null)
    }

    private fun jsonResponse(code: Int, reason: String, body: String): WebResourceResponse {
        return WebResourceResponse(
            "application/json",
            "UTF-8",
            code,
            reason,
            mapOf("Cache-Control" to "no-store"),
            ByteArrayInputStream(body.toByteArray(Charsets.UTF_8))
        )
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()

    private fun pillBg(fillHex: String, strokeHex: String): GradientDrawable = GradientDrawable().apply {
        setColor(Color.parseColor(fillHex))
        setStroke(dp(1), Color.parseColor(strokeHex))
        cornerRadius = dp(16).toFloat()
    }
}
