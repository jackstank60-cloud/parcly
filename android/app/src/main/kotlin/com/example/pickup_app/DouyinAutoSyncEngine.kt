package com.example.pickup_app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.Intent
import android.graphics.Path
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.DisplayMetrics
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.widget.Toast

/**
 * 抖音 / 抖音商城「一键自动同步订单」无障碍状态机引擎（纯本地、仅读物流）。
 *
 * 兼容两套主流入口：
 * - 抖音商城独立版（com.ss.android.ugc.livelite）：先点底栏右下角「我」→ 点「待收货 / 我的订单」→ 逐单「查看物流」；
 * - 抖音主 App / 极速版（com.ss.android.ugc.aweme / .lite）：点底栏「我 / 商城」→「我的订单 → 待收货」→ 逐单「查看物流」。
 *
 * 关键兼容性设计：
 * 1. 使用真实物理屏幕宽高（maximumWindowMetrics / getRealMetrics），避免底栏「我」坐标因系统栏差值被误拦截；
 * 2. 遍历多窗口选取抖音主应用窗口（避免悬浮条/状态栏抢占 rootInActiveWindow）；
 * 3. 兼容字节系 TalkBack 与角标格式（如「我，按钮」「2\n待收货」「待收货 2」「查看物流，按钮」）；
 * 4. 底栏切换优先手势坐标点击，若页面未变化自动穿透重试；
 * 5. 严格正向点击白名单，绝不触碰付款/确认收货/删除/取消/购买等任何交易按钮。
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
    private var lastNavScreenHash: Int = 0
    private var lastListFingerprint: Int = 0
    private var forceGestureNextTap: Boolean = false
    private var tappedMallOnce: Boolean = false
    private var tappedProfileOnce: Boolean = false
    private var tappedPendingTab: Boolean = false
    private var tappedMoreWaitingPopup: Boolean = false
    private var tappedMenuOnce: Boolean = false
    private var logisticsSettleSeen: Boolean = false
    private var pendingGoodsHint: String = ""
    private var lastLineCount: Int = 0

    private val visitedCardSignatures = linkedSetOf<String>()
    private val traceSteps = mutableListOf<String>()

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

        startedAtMs = System.currentTimeMillis()
        phaseEnteredAtMs = startedAtMs
        targetPackage = resolvedPkg
        capturedCount = 0
        scrollCount = 0
        navAttemptCount = 0
        stuckTicks = 0
        lastNavScreenHash = 0
        lastListFingerprint = 0
        forceGestureNextTap = false
        tappedMallOnce = false
        tappedProfileOnce = false
        tappedPendingTab = false
        tappedMoreWaitingPopup = false
        tappedMenuOnce = false
        logisticsSettleSeen = false
        pendingGoodsHint = ""
        lastLineCount = 0
        visitedCardSignatures.clear()
        traceSteps.clear()

        phase = Phase.LAUNCHING
        recordTrace("启动")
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
        mainHandler.postDelayed(tickRunnable, 950L)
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

        val traceHint = if (traceSteps.isNotEmpty()) {
            "（步骤：${traceSteps.takeLast(5).joinToString("→")}，文本$lastLineCount）"
        } else {
            "（文本$lastLineCount）"
        }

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
                "未能自动进入抖音待收货页$traceHint"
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
                Toast.makeText(service.applicationContext, finalText, Toast.LENGTH_LONG).show()
            }
            if (returnToParcly) {
                mainHandler.postDelayed({ bringParclyToFront() }, 320L)
            }
        }
    }

    fun onWindowEvent(packageName: String) {
        if (!isRunning) return
        if (phase == Phase.LAUNCHING && packageName in DouyinCaptureQueue.DOUYIN_PACKAGES) {
            targetPackage = packageName
            transitionTo(Phase.NAV_TO_ORDERS, "已打开抖音，正在点「我」…")
        }
    }

    private fun onTick() {
        val now = System.currentTimeMillis()
        if (now - startedAtMs > MAX_SESSION_MS) {
            stop(reason = "timeout", returnToParcly = true)
            return
        }

        val root = getActiveDouyinRoot()
        val activePkg = root?.packageName?.toString().orEmpty()

        when (phase) {
            Phase.IDLE -> return

            Phase.LAUNCHING -> {
                if (root != null && activePkg in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    targetPackage = activePkg
                    transitionTo(Phase.NAV_TO_ORDERS, "已打开抖音，正在点「我」…")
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
        lastLineCount = lines.size
        val joined = lines.joinToString("\n")
        val screenHash = joined.hashCode()
        val sameAsLastScreen = (screenHash == lastNavScreenHash)
        lastNavScreenHash = screenHash
        forceGestureNextTap = sameAsLastScreen

        val hasBottomNav = hasBottomNavShell(root)
        val isMallApp = targetPackage == "com.ss.android.ugc.livelite" ||
            (joined.contains("购物车") && joined.contains("发现"))
        val onProfilePage = joined.contains("我的订单") ||
            joined.contains("全部订单") ||
            (joined.contains("待付款") && joined.contains("待发货")) ||
            joined.contains("收藏") ||
            joined.contains("足迹") ||
            joined.contains("关注店铺")

        // 0) 如果用户上次正好停在物流详情页，顺手抓下来再返回（绝不把「我」页的物流预览卡误当详情页）
        if (!hasBottomNav && !onProfilePage && looksLikeLogisticsDetailPage(joined)) {
            recordTrace("物流页")
            captureCurrentLogistics(lines)
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            transitionTo(Phase.NAV_TO_ORDERS, "已读取当前物流页，返回订单列表…")
            return
        }

        // 1) 已经在真正的「我的订单」列表页（不含底部主导航栏且不是「我」个人主页）
        if (!hasBottomNav && !onProfilePage && looksLikeOrderListPage(lines, joined)) {
            if (!tappedPendingTab) {
                val pendingTab = findBestClickableText(
                    root,
                    labels = listOf("待收货", "待收货/使用"),
                    maxBottomY = (realScreenHeight() * 0.36f).toInt(),
                    requireVisibleFlag = false
                ) ?: findBestClickableText(
                    root,
                    labels = listOf("待收货", "待收货/使用"),
                    requireVisibleFlag = false
                )
                if (pendingTab != null) {
                    tappedPendingTab = true
                    recordTrace("切待收货")
                    performClick(pendingTab, preferGesture = true)
                    transitionTo(Phase.SCAN_ORDER_LIST, "已进入待收货，正在扫描在途包裹…")
                    return
                }
            }
            recordTrace("订单列表")
            transitionTo(Phase.SCAN_ORDER_LIST, "正在扫描待收货列表…")
            return
        }

        // 2) 关闭开屏广告/升级弹窗（仅在非订单页）
        val popupClose = findBestClickableText(
            root,
            listOf("跳过", "跳过广告", "以后再说", "暂不更新", "暂不", "我知道了"),
            requireVisibleFlag = true
        )
        if (popupClose != null) {
            recordTrace("关弹窗")
            performClick(popupClose)
            return
        }

        // 3) 已经在「我 / 我的」个人页：直接查找并手势点击「待收货」或「我的订单 / 全部订单 / 订单」
        val directPendingOnProfile = findBestClickableText(
            root,
            labels = listOf("待收货", "待收货/使用", "待取件"),
            minTopY = (realScreenHeight() * 0.08f).toInt(),
            maxBottomY = (realScreenHeight() * 0.84f).toInt(),
            requireVisibleFlag = false
        )
        if (directPendingOnProfile != null) {
            navAttemptCount++
            tappedPendingTab = true
            recordTrace("点待收货")
            updateStage("正在进入「待收货」…")
            performClick(directPendingOnProfile, preferGesture = true)
            return
        }

        val myOrders = findBestClickableText(
            root,
            labels = listOf("我的订单", "全部订单", "查看全部订单", "查看全部", "商城订单"),
            minTopY = (realScreenHeight() * 0.08f).toInt(),
            maxBottomY = (realScreenHeight() * 0.84f).toInt(),
            requireVisibleFlag = false
        )
        if (myOrders != null) {
            navAttemptCount++
            recordTrace("点我的订单")
            updateStage("正在打开「我的订单」…")
            performClick(myOrders, preferGesture = true)
            return
        }

        if (onProfilePage || tappedProfileOnce) {
            val shortOrder = findBestClickableText(
                root,
                labels = listOf("订单"),
                minTopY = (realScreenHeight() * 0.12f).toInt(),
                maxBottomY = (realScreenHeight() * 0.78f).toInt(),
                requireVisibleFlag = false
            )
            if (shortOrder != null) {
                navAttemptCount++
                recordTrace("点订单")
                updateStage("正在打开「订单」…")
                performClick(shortOrder, preferGesture = true)
                return
            }
        }

        // 4) 仅在尚未进入「我」主页时，点击底栏右下角「我」
        if (isMallApp) {
            val onMallHome = !onProfilePage && (
                !tappedProfileOnce ||
                    joined.contains("抖音商城") ||
                    joined.contains("2026") ||
                    joined.contains("严选鲜食") ||
                    joined.contains("搜索")
                )
            if (onMallHome) {
                val profileTab = findBottomTab(root, listOf("我", "我的"))
                if (profileTab != null) {
                    tappedProfileOnce = true
                    navAttemptCount++
                    recordTrace("点底栏我")
                    updateStage("正在点击底栏「我」…")
                    dispatchTap(profileTab.bounds.exactCenterX(), profileTab.bounds.exactCenterY())
                    return
                }
                val refTab = findBottomTab(root, listOf("购物车", "消息", "发现"))
                if (hasBottomNav || refTab != null || joined.contains("抖音商城") || joined.contains("领券中心")) {
                    tappedProfileOnce = true
                    navAttemptCount++
                    recordTrace("点右下我")
                    updateStage("正在切换到底栏「我」…")
                    val tapY = refTab?.bounds?.exactCenterY() ?: (realScreenHeight() * 0.955f)
                    dispatchTap(realScreenWidth() * 0.90f, tapY)
                    return
                }
            }
        } else {
            // 抖音主 App：先点底栏右下角「我」，再找「我的订单 / 抖音商城」
            if (!onProfilePage && !tappedProfileOnce) {
                val profileTab = findBottomTab(root, listOf("我", "我的"))
                if (profileTab != null) {
                    tappedProfileOnce = true
                    navAttemptCount++
                    recordTrace("点底栏我")
                    updateStage("正在进入「我」查找我的订单…")
                    dispatchTap(profileTab.bounds.exactCenterX(), profileTab.bounds.exactCenterY())
                    return
                }
            }
            if (!onProfilePage && !tappedMallOnce) {
                val mallTab = findBestClickableText(
                    root,
                    labels = listOf("商城", "抖音商城"),
                    minTopY = (realScreenHeight() * 0.12f).toInt(),
                    requireVisibleFlag = false
                )
                if (mallTab != null) {
                    tappedMallOnce = true
                    navAttemptCount++
                    recordTrace("点商城")
                    updateStage("正在进入抖音商城…")
                    performClick(mallTab, preferGesture = sameAsLastScreen)
                    return
                }
            }
        }

        // 5) 侧边栏菜单（三条杠）仅在抖音主 App 尝试一次；抖音商城独立版订单直接在「我」页面内，严禁点右上角抽屉！
        if (!isMallApp && !tappedMenuOnce && navAttemptCount < 8) {
            val menuNode = findNodeByContentDesc(root, listOf("更多", "菜单", "侧边栏", "功能菜单"))
            if (menuNode != null) {
                tappedMenuOnce = true
                navAttemptCount++
                recordTrace("点菜单")
                updateStage("正在展开侧边栏查找我的订单…")
                performClick(menuNode)
                return
            }
        }

        // 6) 若在「我」主页仍未读到「待收货 / 我的订单」，等待渲染或温和重试；带底栏时绝不乱按返回键
        stuckTicks++
        if (onProfilePage && stuckTicks >= 2 && navAttemptCount < 10) {
            stuckTicks = 0
            navAttemptCount++
            updateStage("正在查找「我的订单 / 待收货」…")
        } else if (!hasBottomNav && stuckTicks >= 3 && navAttemptCount < 10) {
            stuckTicks = 0
            navAttemptCount++
            recordTrace("返回")
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
        } else if (now - phaseEnteredAtMs > 24_000L) {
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
        val hasBottomNav = hasBottomNavShell(root)

        if (!hasBottomNav && looksLikeLogisticsDetailPage(joined)) {
            transitionTo(Phase.WAIT_LOGISTICS, "正在读取物流详情…")
            return
        }

        // 若仍停留在带底栏的「我」主页，退回 NAV_TO_ORDERS 继续点进待收货
        if (hasBottomNav || (!looksLikeOrderListPage(lines, joined) && !tappedMoreWaitingPopup)) {
            transitionTo(Phase.NAV_TO_ORDERS, "正在进入待收货列表…")
            return
        }

        if (joined.contains("暂无相关订单") || joined.contains("暂无订单") || joined.contains("还没有相关订单")) {
            stop(
                reason = if (capturedCount > 0) "completed" else "no_orders",
                returnToParcly = true
            )
            return
        }

        val textBoxes = collectTextWithBounds(root)

        // 1) 优先查找当前屏幕所有「查看物流 / 物流详情」按钮
        val logisticsButtons = findAllNodesByLabel(
            root,
            labels = listOf("查看物流", "物流详情", "物流信息", "查看进度"),
            minTopY = (realScreenHeight() * 0.12f).toInt()
        )
        tappedMoreWaitingPopup = false

        for (btn in logisticsButtons) {
            val goodsHint = inferNearbyGoodsTitle(btn.bounds, textBoxes)
            val sig = buildCardSignature(goodsHint, btn.bounds)
            if (sig in visitedCardSignatures) continue

            visitedCardSignatures.add(sig)
            pendingGoodsHint = goodsHint
            logisticsSettleSeen = false
            forceGestureNextTap = false
            recordTrace("点查看物流")
            updateStage("正在读取第 ${capturedCount + 1} 个包裹物流…")
            performClick(btn, preferGesture = true)
            transitionTo(Phase.WAIT_LOGISTICS, "正在打开物流详情…")
            return
        }

        // 2) 部分抖音版本把「查看物流」折叠在订单卡片左下角的「更多」弹窗中
        val moreButtons = findAllNodesByLabel(
            root,
            labels = listOf("更多"),
            minTopY = (realScreenHeight() * 0.16f).toInt()
        )
        for (moreBtn in moreButtons) {
            val goodsHint = inferNearbyGoodsTitle(moreBtn.bounds, textBoxes)
            val sig = "MORE|" + buildCardSignature(goodsHint, moreBtn.bounds)
            if (sig in visitedCardSignatures) continue

            visitedCardSignatures.add(sig)
            pendingGoodsHint = goodsHint
            tappedMoreWaitingPopup = true
            forceGestureNextTap = false
            recordTrace("点更多")
            performClick(moreBtn, preferGesture = true)
            return
        }

        // 3) 兼容无「查看物流」按钮但卡片内展示物流摘要条（如「运输中」「派送中」「待取件」「已到达」）的布局
        val logisticsPreviewNodes = findLogisticsPreviewNodes(root)
        for (preview in logisticsPreviewNodes) {
            val goodsHint = inferNearbyGoodsTitle(preview.bounds, textBoxes)
            val sig = "ROW|" + buildCardSignature(goodsHint, preview.bounds)
            if (sig in visitedCardSignatures) continue

            visitedCardSignatures.add(sig)
            pendingGoodsHint = goodsHint
            logisticsSettleSeen = false
            recordTrace("点物流条")
            updateStage("正在点开第 ${capturedCount + 1} 个包裹轨迹…")
            performClick(preview, preferGesture = true)
            transitionTo(Phase.WAIT_LOGISTICS, "正在打开物流详情…")
            return
        }

        // 4) 检查是否到达列表底部
        val reachedEnd = joined.contains("没有更多") ||
            joined.contains("已经到底") ||
            joined.contains("猜你喜欢") ||
            joined.contains("为你推荐")
        val fp = joined.hashCode()
        if (reachedEnd || scrollCount >= MAX_SCROLL_PAGES || (scrollCount > 0 && fp == lastListFingerprint)) {
            stop(reason = "completed", returnToParcly = true)
            return
        }

        // 5) 向下翻页扫描更多待收货包裹
        lastListFingerprint = fp
        scrollCount++
        recordTrace("翻页$scrollCount")
        updateStage("正在向下翻页扫描（第 ${scrollCount + 1} 页）…")
        performSwipeUp()
        phaseEnteredAtMs = now
    }

    private fun handleWaitLogistics(root: AccessibilityNodeInfo, now: Long) {
        val lines = collectLines(root)
        val joined = lines.joinToString("\n")

        if (looksLikeLogisticsDetailPage(joined)) {
            if (!logisticsSettleSeen && (now - phaseEnteredAtMs) < 1_400L) {
                logisticsSettleSeen = true
                return
            }
            recordTrace("抓物流")
            captureCurrentLogistics(lines)
            service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            transitionTo(Phase.RETURNING_TO_LIST, "已读取 $capturedCount 个包裹，返回列表…")
            return
        }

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

        if (!hasBottomNavShell(root) && looksLikeOrderListPage(lines, joined)) {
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
            packageName = targetPackage.ifBlank { "com.ss.android.ugc.livelite" },
            lines = enriched,
            force = true
        )
        if (enqueued) {
            capturedCount++
        }
        pendingGoodsHint = ""
    }

    private fun recordTrace(step: String) {
        if (traceSteps.lastOrNull() != step) {
            traceSteps.add(step)
            if (traceSteps.size > 16) traceSteps.removeAt(0)
        }
    }

    private fun transitionTo(next: Phase, message: String) {
        phase = next
        phaseEnteredAtMs = System.currentTimeMillis()
        stuckTicks = 0
        forceGestureNextTap = false
        updateStage(message)
    }

    private fun updateStage(message: String) {
        stageText = message
        overlay.update("抖音同步中 · $message")
        DouyinCaptureQueue.notifyAutoSyncState(currentStateMap())
    }

    /** 多窗口安全获取抖音主应用根节点，避免系统栏/悬浮条抢占 rootInActiveWindow */
    private fun getActiveDouyinRoot(): AccessibilityNodeInfo? {
        val active = service.rootInActiveWindow
        if (active != null && active.packageName?.toString().orEmpty() in DouyinCaptureQueue.DOUYIN_PACKAGES) {
            return active
        }
        val windows = runCatching { service.windows }.getOrNull() ?: return active
        for (w in windows) {
            if (w.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
            val root = w.root ?: continue
            if (root.packageName?.toString().orEmpty() in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                return root
            }
        }
        return active
    }

    private fun resolveInstalledDouyinPackage(): String? {
        val preferred = listOf(
            "com.ss.android.ugc.livelite",  // 优先抖音商城 App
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

    /** 真实物理屏幕宽（包含状态栏/导航栏，与 getBoundsInScreen 坐标系一致） */
    private fun realScreenWidth(): Int {
        val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val w = wm.maximumWindowMetrics.bounds.width()
                if (w > 0) return w
            } else {
                val dm = DisplayMetrics()
                @Suppress("DEPRECATION")
                wm.defaultDisplay?.getRealMetrics(dm)
                if (dm.widthPixels > 0) return dm.widthPixels
            }
        }
        return service.resources.displayMetrics.widthPixels.coerceAtLeast(1)
    }

    /** 真实物理屏幕高（包含状态栏/导航栏，防止底栏「我」坐标被误判越界拦截） */
    private fun realScreenHeight(): Int {
        val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val h = wm.maximumWindowMetrics.bounds.height()
                if (h > 0) return h
            } else {
                val dm = DisplayMetrics()
                @Suppress("DEPRECATION")
                wm.defaultDisplay?.getRealMetrics(dm)
                if (dm.heightPixels > 0) return dm.heightPixels
            }
        }
        return service.resources.displayMetrics.heightPixels.coerceAtLeast(1)
    }

    /** 检测底部主导航栏（发现/消息/购物车/我/首页/朋友/商城），用于把主框架页和订单列表页明确区分开 */
    private fun hasBottomNavShell(root: AccessibilityNodeInfo): Boolean {
        val bottomThreshold = (realScreenHeight() * 0.78f).toInt()
        val navKeywords = listOf("发现", "消息", "购物车", "我", "我的", "首页", "朋友", "商城")
        val hits = HashSet<String>()

        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64 || hits.size >= 2) return
            val t = node.text?.toString()?.trim().orEmpty()
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            val matched = navKeywords.firstOrNull { kw -> matchesLabel(t, kw) || matchesLabel(d, kw) }
            if (matched != null) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (rect.top >= bottomThreshold && rect.width() > 6 && rect.height() > 6) {
                    hits.add(matched)
                }
            }
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        dfs(root, 0)
        return hits.size >= 2
    }

    private fun looksLikeOrderListPage(lines: List<String>, joined: String): Boolean {
        val tabs = listOf("全部", "待付款", "待发货", "待收货", "待评价", "售后")
        val tabHits = tabs.count { t -> lines.any { matchesLabel(it, t) } }
        if (tabHits >= 3) return true
        return (joined.contains("我的订单") || joined.contains("搜索我的订单")) &&
            (joined.contains("待收货") || joined.contains("查看物流"))
    }

    private fun looksLikeLogisticsDetailPage(joined: String): Boolean {
        if ((joined.contains("待付款") && joined.contains("待发货")) ||
            (joined.contains("购物车") && joined.contains("发现"))
        ) {
            return false
        }
        if (WAYBILL_HINT_REGEX.containsMatchIn(joined)) return true
        val strongAnchors = listOf("物流详情", "物流跟踪", "运单号", "快递单号", "官方物流", "取件码", "签收")
        val hits = strongAnchors.count { joined.contains(it) }
        return hits >= 2 || (hits >= 1 && (joined.contains("复制") || joined.contains("快递") || joined.contains("速递") || joined.contains("驿站")))
    }

    /**
     * 兼容字节系无障碍标签格式：
     * - 精确匹配：「我」「待收货」「查看物流」
     * - 前置/后置角标与 TalkBack 后缀：「2\n待收货」「我，按钮」「我，未选中」「待收货 2」「待收货(1)」「查看物流，按钮」
     * - 合并描述容器（长度 >= 3 的语义词）：「我的订单 全部 >」「待收货 2件」
     */
    private fun matchesLabel(candidate: String, target: String): Boolean {
        val s = candidate.trim().replaceFirst(LEADING_BADGE_REGEX, "")
        if (s.isEmpty()) return false
        if (s.equals(target, ignoreCase = true)) return true
        if (target.length >= 3 && s.length <= 24 && s.contains(target, ignoreCase = true)) {
            return true
        }
        if (!s.startsWith(target, ignoreCase = true)) return false
        if (s.length > target.length + 14) return false
        val next = s[target.length]
        return next == ' ' ||
            next == '，' ||
            next == ',' ||
            next == '、' ||
            next == '(' ||
            next == '（' ||
            next == '/' ||
            next == '>' ||
            next == '›' ||
            next == '》' ||
            next == '→' ||
            next == ':' ||
            next == '：' ||
            next == '·' ||
            next == '\n' ||
            next.isDigit()
    }

    private fun collectLines(root: AccessibilityNodeInfo): List<String> {
        val out = LinkedHashSet<String>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64 || out.size >= 400) return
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
            if (node == null || depth > 64 || out.size >= 400) return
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

    /** 专用于查找屏幕底栏 tab（如底栏右下角的「我」），放宽 isVisibleToUser 以兼容自定义 TabLayout */
    private fun findBottomTab(
        root: AccessibilityNodeInfo,
        labels: List<String>
    ): ClickableCandidate? {
        val minTopY = (realScreenHeight() * 0.78f).toInt()
        val matches = findAllNodesByLabel(
            root,
            labels = labels,
            minTopY = minTopY,
            requireVisibleFlag = false
        )
        if (matches.isEmpty()) return null
        return matches.maxByOrNull { it.bounds.centerX() }
    }

    private fun findBestClickableText(
        root: AccessibilityNodeInfo,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE,
        requireVisibleFlag: Boolean = false
    ): ClickableCandidate? {
        val matches = findAllNodesByLabel(
            root,
            labels = labels,
            minTopY = minTopY,
            maxBottomY = maxBottomY,
            requireVisibleFlag = requireVisibleFlag
        )
        if (matches.isEmpty()) return null
        return matches.minByOrNull { c ->
            val idx = labels.indexOfFirst { it.equals(c.label, ignoreCase = true) }
            if (idx >= 0) idx else labels.size
        }
    }

    private fun findAllNodesByLabel(
        root: AccessibilityNodeInfo,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE,
        requireVisibleFlag: Boolean = true
    ): List<ClickableCandidate> {
        val out = mutableListOf<ClickableCandidate>()
        val maxW = realScreenWidth()
        val maxH = realScreenHeight()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64) return
            val t = node.text?.toString()?.trim().orEmpty()
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            val hit = labels.firstOrNull { label -> matchesLabel(t, label) || matchesLabel(d, label) }
            if (hit != null && (!requireVisibleFlag || node.isVisibleToUser)) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (rect.width() > 8 &&
                    rect.height() > 8 &&
                    rect.left >= 0 &&
                    rect.right <= maxW + 16 &&
                    rect.top >= minTopY &&
                    rect.bottom <= maxBottomY &&
                    rect.bottom <= maxH + 16
                ) {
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

    private fun findLogisticsPreviewNodes(root: AccessibilityNodeInfo): List<ClickableCandidate> {
        val minY = (realScreenHeight() * 0.16f).toInt()
        val maxY = (realScreenHeight() * 0.86f).toInt()
        val keywords = listOf("运输中", "派送中", "正在派件", "待取件", "已到达", "已揽收", "已发出")
        val out = mutableListOf<ClickableCandidate>()

        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64) return
            val label = node.text?.toString()?.trim().orEmpty()
            if (label.length in 6..80 && keywords.any { label.contains(it) } && node.isVisibleToUser) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
                if (rect.top in minY..maxY && rect.width() > 120 && rect.height() > 16) {
                    out.add(ClickableCandidate(node = node, label = label, bounds = rect))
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
            if (node == null || depth > 64 || found != null) return
            val d = node.contentDescription?.toString()?.trim().orEmpty()
            if (d.isNotEmpty() && keywords.any { d.contains(it) } && node.isVisibleToUser) {
                val rect = Rect()
                node.getBoundsInScreen(rect)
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

    private fun performClick(target: ClickableCandidate, preferGesture: Boolean = false) {
        if (preferGesture || forceGestureNextTap) {
            dispatchTap(target.bounds.exactCenterX(), target.bounds.exactCenterY())
            return
        }
        clickNodeOrGesture(target.node, target.bounds)
    }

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
        val maxW = realScreenWidth().toFloat()
        val maxH = realScreenHeight().toFloat()
        if (x <= 1f || y <= 1f) return
        val clampedX = x.coerceIn(2f, maxW - 2f)
        val clampedY = y.coerceIn(2f, maxH - 2f)
        val path = Path().apply { moveTo(clampedX, clampedY) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 80L)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        service.dispatchGesture(gesture, null, null)
    }

    private fun performSwipeUp() {
        val x = realScreenWidth() * 0.5f
        val startY = realScreenHeight() * 0.74f
        val endY = realScreenHeight() * 0.28f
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

        private val LEADING_BADGE_REGEX = Regex("^[0-9+\\s]+")

        private val WAYBILL_HINT_REGEX = Regex(
            "(?:SF|YT|JT|JD(?:VA|VB|VC|V|00)?|DPK)\\d{9,15}|\\b(?:7[5-9]|43|46|31|55|98)\\d{10,14}\\b",
            RegexOption.IGNORE_CASE
        )
    }
}
