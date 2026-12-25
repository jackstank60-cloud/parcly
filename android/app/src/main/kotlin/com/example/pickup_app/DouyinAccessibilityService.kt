package com.example.pickup_app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.DisplayMetrics
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.Toast

/**
 * 抖音 / 抖音商城无障碍采集服务（纯本地、零网络）：
 *
 * 1. 仅在抖音（com.ss.android.ugc.aweme）、抖音商城版（com.ss.android.ugc.livelite）、
 *    抖音极速版（com.ss.android.ugc.aweme.lite）前台时工作，对其他应用零读屏、零采集。
 * 2. 默认启用「订单/物流页自动静默识别」（600ms 防抖 + 物流锚点前置过滤 + 文本指纹去重）。
 * 3. 可在 Parcly 设置中按需开启右侧手动「抓」悬浮球，离开抖音系 App 立即隐藏。
 */
class DouyinAccessibilityService : AccessibilityService() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var floatingBall: DouyinFloatingBall? = null
    private var autoSyncEngine: DouyinAutoSyncEngine? = null
    private var currentPackageName: String = ""
    private var lastSilentScreenHash: Int = 0
    private var lastSilentCaptureAtMs: Long = 0L

    private val silentScanRunnable = Runnable {
        performCapture(manual = false)
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        // 运行时再兜底合并一次关键标志位，确保可穿透 ByteDance Lynx 视图子树
        serviceInfo?.let { info ->
            info.flags = info.flags or
                AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS or
                AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS or
                AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
            serviceInfo = info
        }
        floatingBall = DouyinFloatingBall(this) { performCapture(manual = true) }
        autoSyncEngine = DouyinAutoSyncEngine(this)
    }

    fun startAutoSync(): Map<String, Any?> {
        val engine = autoSyncEngine ?: DouyinAutoSyncEngine(this).also { autoSyncEngine = it }
        mainHandler.removeCallbacks(silentScanRunnable)
        floatingBall?.hide()
        return engine.start()
    }

    fun stopAutoSync(): Boolean {
        val engine = autoSyncEngine ?: return false
        if (!engine.isRunning) return false
        engine.stop(reason = "cancelled", returnToParcly = false)
        return true
    }

    fun getAutoSyncState(): Map<String, Any?> {
        return autoSyncEngine?.currentStateMap() ?: mapOf(
            "running" to false,
            "capturedCount" to 0,
            "stageText" to ""
        )
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val pkg = event.packageName?.toString().orEmpty()
        if (pkg.isBlank() || pkg == "com.android.systemui" || pkg == "android") return

        if (autoSyncEngine?.isRunning == true) {
            currentPackageName = pkg
            autoSyncEngine?.onWindowEvent(pkg)
            return
        }

        when (event.eventType) {
            AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                currentPackageName = pkg
                refreshFloatingBallVisibility()
                if (pkg in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    scheduleSilentScan()
                } else {
                    mainHandler.removeCallbacks(silentScanRunnable)
                }
            }

            AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED -> {
                if (pkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) return
                currentPackageName = pkg
                scheduleSilentScan()
            }
        }
    }

    override fun onInterrupt() {
        mainHandler.removeCallbacks(silentScanRunnable)
        autoSyncEngine?.stop(reason = "interrupted", returnToParcly = false)
        floatingBall?.hide()
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(silentScanRunnable)
        autoSyncEngine?.stop(reason = "destroyed", returnToParcly = false)
        autoSyncEngine = null
        floatingBall?.hide()
        floatingBall = null
        if (instance === this) {
            instance = null
        }
        super.onDestroy()
    }

    fun refreshFloatingBallVisibility() {
        val shouldShow = autoSyncEngine?.isRunning != true &&
            DouyinCaptureQueue.isFloatingBallEnabled(this) &&
            currentPackageName in DouyinCaptureQueue.DOUYIN_PACKAGES &&
            Settings.canDrawOverlays(this)
        if (shouldShow) {
            floatingBall?.show()
        } else {
            floatingBall?.hide()
        }
    }

    private fun scheduleSilentScan() {
        if (!DouyinCaptureQueue.isAutoSilentEnabled(this)) return
        mainHandler.removeCallbacks(silentScanRunnable)
        mainHandler.postDelayed(silentScanRunnable, SILENT_DEBOUNCE_MS)
    }

    private fun performCapture(manual: Boolean) {
        val pkg = currentPackageName
        if (pkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) {
            if (manual) showToast("请在抖音或抖音商城订单/物流页点击抓取")
            return
        }

        val lines = collectVisibleTexts()
        val joined = lines.joinToString("\n")

        // 手动点「抓」悬浮球时，若无障碍树未拿到运单号/取件码（如 Lynx 画布），自动用端侧离线 OCR 兜底
        if (manual && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (lines.isEmpty() || !hasStrongWaybillOrCodeSignal(joined))) {
            val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            val (w, h) = if (wm != null) {
                val b = wm.maximumWindowMetrics.bounds
                b.width() to b.height()
            } else {
                val dm = DisplayMetrics()
                @Suppress("DEPRECATION")
                resources.displayMetrics.let { it.widthPixels to it.heightPixels }
            }
            DouyinOcrHelper.captureAndRecognize(this, w, h) { snapshot, _ ->
                val merged = LinkedHashSet<String>(lines.size + (snapshot?.lines?.size ?: 0))
                merged.addAll(lines)
                snapshot?.lines?.let(merged::addAll)
                if (merged.isEmpty()) {
                    showToast("未识别到当前页面物流信息，请稍后再试")
                    return@captureAndRecognize
                }
                val enqueued = DouyinCaptureQueue.enqueue(
                    context = this,
                    source = "accessibility_manual",
                    packageName = pkg,
                    lines = merged.toList(),
                    force = true
                )
                showToast(if (enqueued) "已识别抖音物流页面，切回 Parcly 查看" else "当前页面已采集")
            }
            return
        }

        if (lines.isEmpty()) {
            if (manual) showToast("未读取到当前页面内容，请稍后再试")
            return
        }

        if (!manual) {
            if (!looksLikeLogisticsOrOrderPage(joined)) return
            val screenHash = joined.hashCode()
            val now = System.currentTimeMillis()
            if (screenHash == lastSilentScreenHash && (now - lastSilentCaptureAtMs) < 12_000L) {
                return
            }
            lastSilentScreenHash = screenHash
            lastSilentCaptureAtMs = now
        }

        val source = if (manual) "accessibility_manual" else "accessibility_silent"
        val enqueued = DouyinCaptureQueue.enqueue(
            context = this,
            source = source,
            packageName = pkg,
            lines = lines,
            force = manual
        )

        if (manual) {
            showToast(if (enqueued) "已采集抖音物流页面，切回 Parcly 查看" else "当前页面已采集")
        } else if (enqueued && hasStrongWaybillOrCodeSignal(joined)) {
            showToast("Parcly 已静默同步抖音包裹")
        }
    }

    private fun collectVisibleTexts(): List<String> {
        val root = rootInActiveWindow ?: return emptyList()
        runCatching { root.refresh() }
        val lines = ArrayList<String>(64)
        val seen = HashSet<String>(64)

        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 28 || lines.size >= 220) return
            val t = node.text?.toString()?.trim().orEmpty()
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            if (t.isNotEmpty() && t.length <= 200 && seen.add(t)) {
                lines.add(t)
            }
            if (d.isNotEmpty() && d.length <= 200 && seen.add(d)) {
                lines.add(d)
            }
            val count = node.childCount
            for (i in 0 until count) {
                val child = node.getChild(i) ?: continue
                try {
                    dfs(child, depth + 1)
                } finally {
                    @Suppress("DEPRECATION")
                    child.recycle()
                }
            }
        }

        try {
            dfs(root, 0)
        } finally {
            @Suppress("DEPRECATION")
            root.recycle()
        }
        return lines
    }

    private fun looksLikeLogisticsOrOrderPage(text: String): Boolean {
        var hits = 0
        for (kw in PAGE_ANCHORS) {
            if (text.contains(kw)) {
                hits++
                if (hits >= 2) return true
            }
        }
        return hits >= 1 && hasStrongWaybillOrCodeSignal(text)
    }

    private fun hasStrongWaybillOrCodeSignal(text: String): Boolean {
        return text.contains("运单号") ||
            text.contains("快递单号") ||
            text.contains("物流单号") ||
            text.contains("取件码") ||
            text.contains("提货码") ||
            WAYBILL_SIGNAL_REGEX.containsMatchIn(text)
    }

    private fun showToast(msg: String) {
        mainHandler.post {
            Toast.makeText(applicationContext, msg, Toast.LENGTH_SHORT).show()
        }
    }

    companion object {
        private const val SILENT_DEBOUNCE_MS = 600L

        private val PAGE_ANCHORS = listOf(
            "物流详情",
            "查看物流",
            "官方物流",
            "运单号",
            "快递单号",
            "物流单号",
            "订单编号",
            "订单详情",
            "我的订单",
            "待取件",
            "取件码",
            "提货码",
            "已代收",
            "包裹已签收",
            "包裹派送中",
            "包裹运输中",
            "商家已发货",
            "预计送达"
        )

        private val WAYBILL_SIGNAL_REGEX = Regex(
            """(?<![A-Za-z0-9])(?:SF|JT|YT|JD|ST|DPK)[A-Za-z0-9]{10,16}(?![A-Za-z0-9])""",
            RegexOption.IGNORE_CASE
        )

        @Volatile
        var instance: DouyinAccessibilityService? = null
            private set
    }
}
