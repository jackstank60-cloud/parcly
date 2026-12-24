package com.example.pickup_app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.graphics.Path
import android.graphics.Rect
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.Toast

/**
 * 抖音 / 抖音商城「一键自动同步订单」无障碍状态机引擎（纯本地、仅读物流）。
 *
 * 工作流程：
 * 1. 自动拉起已安装的抖音商城 App（优先）或抖音 App；
 * 2. 自动导航至「我的订单 -> 待收货」；
 * 3. 在待收货列表中依次定位未访问订单卡片，记录商品标题上下文并点击「查看物流」；
 * 4. 在物流详情页提取整页文本树并入队 [DouyinCaptureQueue]，随即返回列表继续下一单；
 * 5. 自动上滑翻页（最多 4 页 / 15 单），到底或完成或超时（65s）后自动切回 Parcly。
 *
 * 安全护栏：
 * - 严格正向点击白名单，绝不点击付款/确认收货/删除/取消/客服/购买等任何交易按钮；
 * - 顶部悬浮条提供「停止」按钮随时可中断；
 * - 所有数据仅落盘本机，无网络上报。
 */
class DouyinAutoSyncEngine(
    private val service: DouyinAccessibilityService
) {
    private enum class Phase {
        IDLE,
        LAUNCHING,
        NAV_TO_ORDERS,
        SCAN_ORDER_LIST,
        WAIT_LOGISTICS,
        RETURNING_TO_LIST
    }

    private data class ClickableCandidate(
        val node: AccessibilityNodeInfo,
        val label: String,
        val bounds: Rect
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val overlay = DouyinSyncOverlay(service) {
        stop(reason = "cancelled", stageText = "已手动停止抖音同步", returnToParcly = true)
    }

    private var phase: Phase = Phase.IDLE
    private var startedAtMs: Long = 0L
    private var phaseEnteredAtMs: Long = 0L
    private var targetPackage: String = ""
    private var stageText: String = ""

    private var capturedCount: Int = 0
    private var scrollCount: Int = 0
    private var navAttemptCount: Int = 0
    private var stuckTicks: Int = 0
    private var lastListFingerprint: Int = 0
    private var tappedMallOnce: Boolean = false
    private var tappedProfileOnce: Boolean = false
    private var tappedPendingTab: Boolean = false
    private var tappedMoreWaitingPopup: Boolean = false
    private var logisticsSettleSeen: Boolean = false
    private var pendingGoodsHint: String = ""

    private val visitedCardSignatures = linkedSetOf<String>()

    private val tickRunnable = object : Runnable {
        override fun run() {
            if (phase == Phase.IDLE) return
            runCatching { onTick() }.onFailure {
                stop(reason = "error", stageText = "抖音同步异常中断，已保存已抓包裹", returnToParcly = true)
            }
            if (phase != Phase.IDLE) {
                mainHandler.postDelayed(this, TICK_INTERVAL_MS)
            }
        }
    }

    val isRunning: Boolean
        get() = phase != Phase.IDLE

    fun currentStateMap(): Map<String, Any?> = mapOf(
        "running" to isRunning,
        "capturedCount" to capturedCount,
        "stageText" to stageText,
        "targetPackage" to targetPackage
    )

    fun start(): Map<String, Any?> {
        if (isRunning) {
            return mapOf(
                "started" to true,
                "alreadyRunning" to true,
                "targetPackage" to targetPackage
            )
        }

        val resolvedPkg = resolveInstalledDouyinPackage()
        if (resolvedPkg == null) {
            return mapOf(
                "started" to false,
                "reason" to "not_installed"
            )
        }

        // 重置会话状态
        startedAtMs = System.currentTimeMillis()
        phaseEnteredAtMs = startedAtMs
        targetPackage = resolvedPkg
        capturedCount = 0
        scrollCount = 0
        navAttemptCount = 0
        stuckTicks = 0
        lastListFingerprint = 0
        tappedMallOnce = false
        tappedProfileOnce = false
        tappedPendingTab = false
        tappedMoreWaitingPopup = false
        logisticsSettleSeen = false
        pendingGoodsHint = ""
        visitedCardSignatures.clear()

        phase = Phase.LAUNCHING
        updateStage("正在打开抖音商城…")

        val launched = launchPackage(resolvedPkg)
        if (!launched) {
            phase = Phase.IDLE
            overlay.hide()
            return mapOf(
                "started" to false,
                "reason" to "launch_failed"
            )
        }

        mainHandler.removeCallbacks(tickRunnable)
        mainHandler.postDelayed(tickRunnable, 900L)
        return mapOf(
            "started" to true,
            "targetPackage" to resolvedPkg
        )
    }

    fun stop(
        reason: String = "cancelled",
        stageText: String? = null,
        returnToParcly: Boolean = false
    ) {
        val wasRunning = isRunning
        mainHandler.removeCallbacks(tickRunnable)
        phase = Phase.IDLE
        overlay.hide()

        val finalText = stageText ?: when (reason) {
            "completed" -> if (capturedCount > 0) {
                "抖音同步完成，已读取 $capturedCount 个包裹物流"
            } else {
                "抖音同步完成，未发现待收货包裹"
            }
            "no_orders" -> "抖音待收货列表为空"
            "timeout" -> if (capturedCount > 0) {
                "同步超时结束，已读取 $capturedCount 个包裹"
            } else {
                "未能自动进入抖音待收货页，请稍后重试或手动滑到订单页"
            }
            else -> if (capturedCount > 0) {
                "已停止同步，已保留 $capturedCount 个包裹"
            } else {
                "已停止抖音同步"
            }
        }
        this.stageText = finalText

        if (wasRunning) {
            DouyinCaptureQueue.notifyAutoSyncState(
                mapOf(
                    "running" to false,
                    "finished" to true,
                    "reason" to reason,
                    "capturedCount" to capturedCount,
                    "stageText" to finalText
                )
            )
            mainHandler.post {
                Toast.makeText(service.applicationContext, finalText, Toast.LENGTH_SHORT).show()
            }
            if (returnToParcly) {
                mainHandler.postDelayed({ bringParclyToFront() }, 320L)
            }
        }
    }

    /** 收到窗口或内容事件时可小幅提前唤醒，但不打断最小冷却 */
    fun onWindowEvent(packageName: String) {
        if (!isRunning) return
        if (phase == Phase.LAUNCHING && packageName in DouyinCaptureQueue.DOUYIN_PACKAGES) {
            targetPackage = packageName
            transitionTo(Phase.NAV_TO_ORDERS, "已打开抖音，正在进入我的订单…")
        }
    }

    private fun onTick() {
        val now = System.currentTimeMillis()
        if (now - startedAtMs > MAX_SESSION_MS) {
            stop(reason = "timeout", returnToParcly = true)
            return
        }

        val root = service.rootInActiveWindow
        val activePkg = root?.packageName?.toString().orEmpty()

        when (phase) {
            Phase.IDLE -> return

            Phase.LAUNCHING -> {
                if (activePkg in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    targetPackage = activePkg
                    transitionTo(Phase.NAV_TO_ORDERS, "已打开抖音，正在进入我的订单…")
                    return
                }
                if (now - phaseEnteredAtMs > 10_000L) {
                    stop(reason = "timeout", stageText = "未检测到抖音前台启动，请重试", returnToParcly = true)
                }
            }

            Phase.NAV_TO_ORDERS -> {
                if (root == null || activePkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    if (now - phaseEnteredAtMs > 8_000L) {
                        launchPackage(targetPackage)
                        phaseEnteredAtMs = now
                    }
                    return
                }
                handleNavToOrders(root, now)
            }

            Phase.SCAN_ORDER_LIST -> {
                if (root == null || activePkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    if (now - phaseEnteredAtMs > 5_000L) {
                        stop(reason = "completed", returnToParcly = true)
                    }
                    return
                }
                handleScanOrderList(root, now)
            }

            Phase.WAIT_LOGISTICS -> {
                if (root == null || activePkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) return
                handleWaitLogistics(root, now)
            }

            Phase.RETURNING_TO_LIST -> {
                if (root == null || activePkg !in DouyinCaptureQueue.DOUYIN_PACKAGES) return
                handleReturningToList(root, now)
            }
        }
    }

    private fun handleNavToOrders(root: AccessibilityNodeInfo, now: Long) {
        val lines = collectLines(root)
        val joined = lines.joinToString("\n")

        // 0) 如果用户上次正好停在物流详情页，先直接顺手抓下来再返回订单列表
        if (looksLikeLogisticsDetailPage(joined)) {
            captureCurrentLogistics(lines)
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            transitionTo(Phase.NAV_TO_ORDERS, "已顺手读取当前物流页，返回订单列表…")
            return
        }

        // 1) 已经在「我的订单」页面：切到「待收货」标签后开始扫描
        if (looksLikeOrderListPage(lines, joined)) {
            if (!tappedPendingTab) {
                val pendingNode = findBestClickableText(root, listOf("待收货", "待收货/使用"))
                if (pendingNode != null) {
                    tappedPendingTab = true
                    clickNodeOrGesture(pendingNode.node, pendingNode.bounds)
                    transitionTo(Phase.SCAN_ORDER_LIST, "已进入待收货，正在扫描在途包裹…")
                    return
                }
            }
            transitionTo(Phase.SCAN_ORDER_LIST, "正在扫描待收货列表…")
            return
        }

        // 2) 先关闭开屏广告/升级弹窗/引导层
        val popupClose = findBestClickableText(
            root,
            listOf("跳过", "跳过广告", "以后再说", "暂不更新", "暂不", "我知道了")
        )
        if (popupClose != null) {
            clickNodeOrGesture(popupClose.node, popupClose.bounds)
            return
        }

        // 3) 页面上已经能看到「我的订单」或「全部订单」：直接点！
        val myOrders = findBestClickableText(
            root,
            listOf("我的订单", "全部订单", "商城订单")
        )
        if (myOrders != null) {
            navAttemptCount++
            updateStage("正在打开「我的订单」…")
            clickNodeOrGesture(myOrders.node, myOrders.bounds)
            return
        }

        // 4) 抖音商城独立版通常底栏有「我的」，抖音主 App 顶/底栏有「商城」和「我」
        val isMallApp = targetPackage == "com.ss.android.ugc.livelite"
        if (!isMallApp && !tappedMallOnce) {
            val mallTab = findBestClickableText(root, listOf("商城", "抖音商城"))
            if (mallTab != null) {
                tappedMallOnce = true
                navAttemptCount++
                updateStage("正在进入抖音商城…")
                clickNodeOrGesture(mallTab.node, mallTab.bounds)
                return
            }
        }

        if (!tappedProfileOnce) {
            val profileTab = findBestClickableText(root, listOf("我的", "我"))
            if (profileTab != null) {
                tappedProfileOnce = true
                navAttemptCount++
                updateStage("正在进入「我」查找我的订单…")
                clickNodeOrGesture(profileTab.node, profileTab.bounds)
                return
            }
        }

        // 5) 如果在「我」主页仍未看到「我的订单」，尝试点「抖音商城」入口或右上角侧边栏菜单
        val mallEntry = findBestClickableText(root, listOf("抖音商城", "商城"))
        if (mallEntry != null && navAttemptCount < 6) {
            navAttemptCount++
            updateStage("正在进入抖音商城入口…")
            clickNodeOrGesture(mallEntry.node, mallEntry.bounds)
            return
        }

        val menuNode = findNodeByContentDesc(root, listOf("更多", "菜单", "侧边栏", "功能菜单"))
        if (menuNode != null && navAttemptCount < 8) {
            navAttemptCount++
            updateStage("正在展开侧边栏查找我的订单…")
            clickNodeOrGesture(menuNode.node, menuNode.bounds)
            return
        }

        // 兜底：若卡在某个二级页，轻按一次返回重试
        stuckTicks++
        if (stuckTicks >= 3 && navAttemptCount < 10) {
            stuckTicks = 0
            navAttemptCount++
            tappedMallOnce = false
            tappedProfileOnce = false
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
        } else if (now - phaseEnteredAtMs > 22_000L) {
            stop(reason = "timeout", returnToParcly = true)
        }
    }

    private fun handleScanOrderList(root: AccessibilityNodeInfo, now: Long) {
        if (capturedCount >= MAX_ORDERS_PER_RUN) {
            stop(reason = "completed", returnToParcly = true)
            return
        }

        val lines = collectLines(root)
        val joined = lines.joinToString("\n")

        // 如果已经在物流详情页（例如上次点击较慢才跳转）
        if (looksLikeLogisticsDetailPage(joined)) {
            transitionTo(Phase.WAIT_LOGISTICS, "正在读取物流详情…")
            return
        }

        // 如果意外退出了订单列表页，切回导航阶段
        if (!looksLikeOrderListPage(lines, joined) && !tappedMoreWaitingPopup) {
            transitionTo(Phase.NAV_TO_ORDERS, "重新定位我的订单页…")
            return
        }

        // 明确的空列表提示
        if (joined.contains("暂无相关订单") || joined.contains("暂无订单") || joined.contains("还没有相关订单")) {
            stop(
                reason = if (capturedCount > 0) "completed" else "no_orders",
                returnToParcly = true
            )
            return
        }

        // 1) 查找当前屏幕所有「查看物流 / 物流详情」按钮
        val logisticsButtons = findAllNodesByExactOrContains(
            root,
            exactLabels = listOf("查看物流", "物流详情", "物流信息", "查看进度")
        )
        tappedMoreWaitingPopup = false

        val textBoxes = collectTextWithBounds(root)
        for (btn in logisticsButtons) {
            val goodsHint = inferNearbyGoodsTitle(btn.bounds, textBoxes)
            val sig = buildCardSignature(goodsHint, btn.bounds)
            if (sig in visitedCardSignatures) continue

            visitedCardSignatures.add(sig)
            pendingGoodsHint = goodsHint
            logisticsSettleSeen = false
            updateStage("正在读取第 ${capturedCount + 1} 个包裹物流…")
            clickNodeOrGesture(btn.node, btn.bounds)
            transitionTo(Phase.WAIT_LOGISTICS, "正在打开物流详情…")
            return
        }

        // 2) 部分抖音版本把「查看物流」折叠在订单卡片的「更多」弹窗中
        val moreButtons = findAllNodesByExactOrContains(root, exactLabels = listOf("更多"))
            .filter { it.bounds.top > 260 } // 排除顶部标题栏「更多」菜单
        for (moreBtn in moreButtons) {
            val goodsHint = inferNearbyGoodsTitle(moreBtn.bounds, textBoxes)
            val sig = "MORE|" + buildCardSignature(goodsHint, moreBtn.bounds)
            if (sig in visitedCardSignatures) continue

            visitedCardSignatures.add(sig)
            pendingGoodsHint = goodsHint
            tappedMoreWaitingPopup = true
            clickNodeOrGesture(moreBtn.node, moreBtn.bounds)
            return
        }

        // 3) 检查是否已经滑到列表底部
        val reachedEnd = joined.contains("没有更多") ||
            joined.contains("已经到底") ||
            joined.contains("猜你喜欢") ||
            joined.contains("为你推荐")
        val fp = joined.hashCode()
        if (reachedEnd || scrollCount >= MAX_SCROLL_PAGES || (scrollCount > 0 && fp == lastListFingerprint)) {
            stop(reason = "completed", returnToParcly = true)
            return
        }

        // 4) 向下翻页扫描更多待收货包裹
        lastListFingerprint = fp
        scrollCount++
        updateStage("正在向下翻页扫描（第 ${scrollCount + 1} 页）…")
        performSwipeUp()
        phaseEnteredAtMs = now
    }

    private fun handleWaitLogistics(root: AccessibilityNodeInfo, now: Long) {
        val lines = collectLines(root)
        val joined = lines.joinToString("\n")

        if (looksLikeLogisticsDetailPage(joined)) {
            // 等待 1 个 tick 让 Lynx 物流轨迹与运单号完全渲染稳定
            if (!logisticsSettleSeen && (now - phaseEnteredAtMs) < 1_400L) {
                logisticsSettleSeen = true
                return
            }
            captureCurrentLogistics(lines)
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            transitionTo(Phase.RETURNING_TO_LIST, "已读取 $capturedCount 个包裹，返回列表…")
            return
        }

        // 若超时仍未进入物流页（例如虚拟商品或点击未命中），返回列表继续下一单
        if (now - phaseEnteredAtMs > 4_200L) {
            if (!looksLikeOrderListPage(lines, joined)) {
                service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            }
            transitionTo(Phase.RETURNING_TO_LIST, "跳过非物流页，继续下一单…")
        }
    }

    private fun handleReturningToList(root: AccessibilityNodeInfo, now: Long) {
        val lines = collectLines(root)
        val joined = lines.joinToString("\n")

        if (looksLikeOrderListPage(lines, joined)) {
            transitionTo(Phase.SCAN_ORDER_LIST, "已抓取 $capturedCount 个，继续扫描…")
            return
        }

        if (now - phaseEnteredAtMs > 1_800L) {
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            phaseEnteredAtMs = now
        }
        if (now - phaseEnteredAtMs > 4_000L) {
            transitionTo(Phase.NAV_TO_ORDERS, "重新定位我的订单页…")
        }
    }

    private fun captureCurrentLogistics(lines: List<String>) {
        val enriched = mutableListOf<String>()
        if (pendingGoodsHint.isNotBlank() && lines.none { it.contains(pendingGoodsHint) }) {
            enriched.add(pendingGoodsHint)
        }
        enriched.addAll(lines)

        val enqueued = DouyinCaptureQueue.enqueue(
            context = service,
            source = "accessibility_auto_sync",
            packageName = targetPackage.ifBlank { "com.ss.android.ugc.aweme" },
            lines = enriched,
            force = true
        )
        if (enqueued) {
            capturedCount++
        }
        pendingGoodsHint = ""
    }

    private fun transitionTo(next: Phase, message: String) {
        phase = next
        phaseEnteredAtMs = System.currentTimeMillis()
        stuckTicks = 0
        updateStage(message)
    }

    private fun updateStage(message: String) {
        stageText = message
        overlay.update("抖音同步中 · $message")
        DouyinCaptureQueue.notifyAutoSyncState(currentStateMap())
    }

    private fun resolveInstalledDouyinPackage(): String? {
        val preferred = listOf(
            "com.ss.android.ugc.livelite",  // 优先抖音商城 App（界面更清爽无短视频干扰）
            "com.ss.android.ugc.aweme",     // 抖音主 App
            "com.ss.android.ugc.aweme.lite" // 抖音极速版
        )
        for (pkg in preferred) {
            if (service.packageManager.getLaunchIntentForPackage(pkg) != null) {
                return pkg
            }
        }
        return null
    }

    private fun launchPackage(pkg: String): Boolean {
        val intent = service.packageManager.getLaunchIntentForPackage(pkg)
        if (intent != null) {
            return runCatching {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                service.startActivity(intent)
                true
            }.getOrDefault(false)
        }
        return runCatching {
            val fallback = Intent(Intent.ACTION_VIEW, Uri.parse("snssdk1128://"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            service.startActivity(fallback)
            true
        }.getOrDefault(false)
    }

    private fun bringParclyToFront() {
        runCatching {
            val intent = service.packageManager.getLaunchIntentForPackage(service.packageName)
            if (intent != null) {
                intent.addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP
                )
                service.startActivity(intent)
            }
        }
    }

    private fun looksLikeOrderListPage(lines: List<String>, joined: String): Boolean {
        val tabs = listOf("全部", "待付款", "待发货", "待收货", "待评价", "售后")
        val tabHits = tabs.count { t -> lines.any { it == t || it.startsWith("$t ") } }
        if (tabHits >= 3) return true
        return (joined.contains("我的订单") || joined.contains("搜索我的订单")) &&
            (joined.contains("待收货") || joined.contains("查看物流"))
    }

    private fun looksLikeLogisticsDetailPage(joined: String): Boolean {
        if (WAYBILL_HINT_REGEX.containsMatchIn(joined)) return true
        val strongAnchors = listOf("物流详情", "物流跟踪", "运单号", "快递单号", "官方物流", "取件码", "签收")
        val hits = strongAnchors.count { joined.contains(it) }
        return hits >= 2 || (hits >= 1 && (joined.contains("复制") || joined.contains("快递") || joined.contains("速递") || joined.contains("驿站")))
    }

    private fun collectLines(root: AccessibilityNodeInfo): List<String> {
        val out = LinkedHashSet<String>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 28 || out.size >= 260) return
            node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let(out::add)
            node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let(out::add)
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        dfs(root, 0)
        return out.toList()
    }

    private fun collectTextWithBounds(root: AccessibilityNodeInfo): List<Pair<String, Rect>> {
        val out = mutableListOf<Pair<String, Rect>>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 28 || out.size >= 260) return
            val label = node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() }
                ?: node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() }
            if (label != null && label.length in 4..90) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (!rect.isEmpty) {
                    out.add(label to rect)
                }
            }
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        dfs(root, 0)
        return out
    }

    /** 根据「查看物流」按钮上方邻近卡片区域推断商品标题，弥补部分物流页不重复展示商品名的情况 */
    private fun inferNearbyGoodsTitle(btnBounds: Rect, textBoxes: List<Pair<String, Rect>>): String {
        val topBound = (btnBounds.top - 520).coerceAtLeast(120)
        val candidates = textBoxes.filter { (txt, rect) ->
            rect.bottom <= btnBounds.top &&
                rect.top >= topBound &&
                txt.length >= 6 &&
                !txt.startsWith("¥") &&
                !txt.startsWith("￥") &&
                !txt.contains("实付") &&
                !txt.contains("查看物流") &&
                !txt.contains("确认收货") &&
                !txt.contains("延长收货") &&
                !txt.contains("再来一单") &&
                !txt.contains("退换") &&
                !txt.contains("售后") &&
                !txt.contains("卖家已发货") &&
                !txt.contains("运输中") &&
                !txt.contains("派送中") &&
                !txt.contains("待收货") &&
                !txt.contains("官方旗舰店")
        }.sortedByDescending { it.first.length }
        return candidates.firstOrNull()?.first?.take(42).orEmpty()
    }

    private fun buildCardSignature(goodsHint: String, bounds: Rect): String {
        if (goodsHint.isNotBlank()) return "G|$goodsHint"
        return "P|$scrollCount|${bounds.top / 90}"
    }

    private fun findBestClickableText(
        root: AccessibilityNodeInfo,
        labels: List<String>
    ): ClickableCandidate? {
        val matches = findAllNodesByExactOrContains(root, exactLabels = labels)
        if (matches.isEmpty()) return null
        // 按 labels 优先级排序
        return matches.minByOrNull { c ->
            val idx = labels.indexOfFirst { it.equals(c.label, ignoreCase = true) }
            if (idx >= 0) idx else labels.size
        }
    }

    private fun findAllNodesByExactOrContains(
        root: AccessibilityNodeInfo,
        exactLabels: List<String>
    ): List<ClickableCandidate> {
        val out = mutableListOf<ClickableCandidate>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 28) return
            val t = node.text?.toString()?.trim().orEmpty()
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            val hit = exactLabels.firstOrNull { label ->
                t.equals(label, ignoreCase = true) || d.equals(label, ignoreCase = true)
            }
            if (hit != null && node.isVisibleToUser) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (rect.width() > 8 && rect.height() > 8) {
                    out.add(ClickableCandidate(node = node, label = hit, bounds = rect))
                }
            }
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        dfs(root, 0)
        return out.sortedBy { it.bounds.top }
    }

    private fun findNodeByContentDesc(
        root: AccessibilityNodeInfo,
        keywords: List<String>
    ): ClickableCandidate? {
        var found: ClickableCandidate? = null
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 24 || found != null) return
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            if (d.isNotEmpty() && keywords.any { d.contains(it) } && node.isVisibleToUser) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                // 侧边栏菜单通常在屏幕右上区域
                if (rect.top in 0..380 && rect.width() > 8 && rect.height() > 8) {
                    found = ClickableCandidate(node = node, label = d, bounds = rect)
                    return
                }
            }
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        dfs(root, 0)
        return found
    }

    /** 优先走无障碍节点点击；若 Lynx 自定义节点不可点击，退回坐标手势轻触 */
    private fun clickNodeOrGesture(node: AccessibilityNodeInfo, bounds: Rect) {
        var cursor: AccessibilityNodeInfo? = node
        var hops = 0
        while (cursor != null && hops <= 4) {
            if (cursor.isClickable && cursor.isEnabled) {
                if (cursor.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                    return
                }
            }
            cursor = cursor.parent
            hops++
        }
        if (!bounds.isEmpty) {
            dispatchTap(bounds.exactCenterX(), bounds.exactCenterY())
        }
    }

    private fun dispatchTap(x: Float, y: Float) {
        if (x <= 0f || y <= 0f) return
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 65L)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        service.dispatchGesture(gesture, null, null)
    }

    private fun performSwipeUp() {
        val dm = service.resources.displayMetrics
        val x = dm.widthPixels * 0.5f
        val startY = dm.heightPixels * 0.74f
        val endY = dm.heightPixels * 0.28f
        val path = Path().apply {
            moveTo(x, startY)
            lineTo(x, endY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 420L)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        service.dispatchGesture(gesture, null, null)
    }

    companion object {
        private const val TICK_INTERVAL_MS = 950L
        private const val MAX_SESSION_MS = 65_000L
        private const val MAX_ORDERS_PER_RUN = 15
        private const val MAX_SCROLL_PAGES = 4

        private val WAYBILL_HINT_REGEX = Regex(
            "(?:SF|YT|JT|JD(?:VA|VB|VC|V|00)?|DPK)\\d{9,15}|\\b(?:7[5-9]|43|46|31|55|98)\\d{10,14}\\b",
            RegexOption.IGNORE_CASE
        )
    }
}
