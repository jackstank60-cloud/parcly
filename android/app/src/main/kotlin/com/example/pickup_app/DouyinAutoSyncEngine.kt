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
 * 抖音 / 抖音商城「一键自动同步订单」无障碍 + 端侧离线 OCR 混合引擎（纯本地、仅读物流）。
 *
 * 兼容两套主流入口：
 * - 抖音商城独立版（com.ss.android.ugc.livelite）：先点底栏右下角「我」→ 点「待收货 / 我的订单 / 全部」→ 逐单「查看物流」；
 * - 抖音主 App / 极速版（com.ss.android.ugc.aweme / .lite）：点底栏「我 / 商城」→「我的订单 → 待收货」→ 逐单「查看物流」。
 *
 * 关键兼容性设计：
 * 1. 先走无障碍节点树（零延迟），遇到 ByteDance LynxView / FlattenUI 画布不暴露子节点时，
 *    自动无缝切换至 Android 11+ 无障碍截屏 + Bundled ML Kit 中文离线 OCR 识别并定位点击坐标；
 * 2. 支持「待支付」与「待付款」两种标签文案；
 * 3. 使用真实物理屏幕宽高（maximumWindowMetrics / getRealMetrics），避免底栏/OCR 坐标被系统栏差值截断；
 * 4. 严格正向点击白名单，绝不触碰付款/确认收货/删除/取消/购买等任何交易按钮。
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

    private data class ActionTarget(
        val label: String,
        val bounds: Rect,
        val a11yNode: AccessibilityNodeInfo? = null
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
    private var lastMatchedUiHints: List<String> = emptyList()

    // 端侧离线 OCR 状态
    private var latestOcr: DouyinOcrHelper.OcrSnapshot? = null
    private var ocrInFlight: Boolean = false
    private var lastOcrRequestAtMs: Long = 0L
    private var lastActionAtMs: Long = 0L
    private var lastOcrErrorCode: Int = 0

    private val visitedCardSignatures = linkedSetOf<String>()
    private val visitedCenterYsOnPage = mutableListOf<Int>()
    private val capturedWaybills = HashSet<String>()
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
        lastMatchedUiHints = emptyList()
        latestOcr = null
        ocrInFlight = false
        lastOcrRequestAtMs = 0L
        lastActionAtMs = 0L
        lastOcrErrorCode = 0
        visitedCardSignatures.clear()
        visitedCenterYsOnPage.clear()
        capturedWaybills.clear()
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
        latestOcr = null
        ocrInFlight = false
        overlay.hide()

        val seen = if (lastMatchedUiHints.isEmpty()) "无" else lastMatchedUiHints.take(4).joinToString(",")
        val trace = traceSteps.takeLast(4).joinToString("→")
        val errPart = if (lastOcrErrorCode != 0) "|e$lastOcrErrorCode" else ""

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
                "同步超时($trace|文$lastLineCount|见:$seen$errPart)"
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

        val roots = getActiveDouyinRoots()
        val activePkg = roots.firstOrNull()?.packageName?.toString().orEmpty()

        when (phase) {
            Phase.IDLE -> return

            Phase.LAUNCHING -> {
                if (roots.isNotEmpty() && activePkg in DouyinCaptureQueue.DOUYIN_PACKAGES) {
                    targetPackage = activePkg
                    transitionTo(Phase.NAV_TO_ORDERS, "已打开抖音，正在点「我」…")
                    return
                }
                if (now - phaseEnteredAtMs > 10_000L) {
                    stop(reason = "timeout", stageText = "未检测到抖音前台启动，请重试", returnToParcly = true)
                }
            }

            Phase.NAV_TO_ORDERS -> {
                if (roots.isEmpty()) {
                    if (now - phaseEnteredAtMs > 8_000L) {
                        launchPackage(targetPackage)
                        phaseEnteredAtMs = now
                    }
                    return
                }
                handleNavToOrders(roots, now)
            }

            Phase.SCAN_ORDER_LIST -> {
                if (roots.isEmpty()) {
                    if (now - phaseEnteredAtMs > 5_000L) {
                        stop(reason = "completed", returnToParcly = true)
                    }
                    return
                }
                handleScanOrderList(roots, now)
            }

            Phase.WAIT_LOGISTICS -> {
                if (roots.isEmpty()) return
                handleWaitLogistics(roots, now)
            }

            Phase.RETURNING_TO_LIST -> {
                if (roots.isEmpty()) return
                handleReturningToList(roots, now)
            }
        }
    }

    private fun handleNavToOrders(roots: List<AccessibilityNodeInfo>, now: Long) {
        val ocr = freshOcr(now)
        val a11yLines = collectLines(roots)
        val lines = mergeLines(a11yLines, ocr?.lines.orEmpty())
        lastLineCount = lines.size
        val joined = lines.joinToString("\n")
        lastMatchedUiHints = DIAG_UI_KEYWORDS.filter { joined.contains(it) }

        val screenHash = joined.hashCode()
        val sameAsLastScreen = (screenHash == lastNavScreenHash)
        lastNavScreenHash = screenHash
        forceGestureNextTap = sameAsLastScreen

        val hasBottomNav = hasBottomNavShell(roots) || hasBottomNavInOcr(ocr)
        val isMallApp = targetPackage == "com.ss.android.ugc.livelite" ||
            (joined.contains("购物车") && joined.contains("发现"))
        val hasOrderBar = joined.contains("待付款") || joined.contains("待支付")
        val onProfilePage = joined.contains("我的订单") ||
            joined.contains("全部订单") ||
            (hasOrderBar && joined.contains("待发货")) ||
            joined.contains("我的资产") ||
            joined.contains("收藏") ||
            joined.contains("足迹") ||
            joined.contains("关注店铺") ||
            joined.contains("关注的店")

        // 0) 如果用户上次正好停在物流详情页，顺手抓下来再返回（绝不把「我」页的迷你物流卡误当详情页）
        if (!hasBottomNav && !onProfilePage && looksLikeLogisticsDetailPage(joined)) {
            recordTrace("物流页")
            captureCurrentLogistics(lines)
            performBack()
            transitionTo(Phase.NAV_TO_ORDERS, "已读取当前物流页，返回订单列表…")
            return
        }

        // 1) 已经在真正的「我的订单」列表页（不含底部主导航栏且不是「我」个人主页）
        if (!hasBottomNav && !onProfilePage && looksLikeOrderListPage(lines, joined)) {
            if (!tappedPendingTab) {
                val pendingTab = findBestTarget(
                    roots,
                    ocr,
                    labels = listOf("待收货", "待收货/使用"),
                    maxBottomY = (realScreenHeight() * 0.36f).toInt(),
                    requireVisibleFlag = false
                ) ?: findBestTarget(
                    roots,
                    ocr,
                    labels = listOf("待收货", "待收货/使用"),
                    requireVisibleFlag = false
                )
                if (pendingTab != null) {
                    tappedPendingTab = true
                    recordTrace("切待收货")
                    performActionTarget(pendingTab, preferGesture = true)
                    transitionTo(Phase.SCAN_ORDER_LIST, "已进入待收货，正在扫描在途包裹…")
                    return
                }
            }
            recordTrace("订单列表")
            transitionTo(Phase.SCAN_ORDER_LIST, "正在扫描待收货列表…")
            return
        }

        // 2) 关闭开屏广告/升级弹窗（仅在非订单页）
        val popupClose = findBestTarget(
            roots,
            ocr,
            labels = listOf("跳过", "跳过广告", "以后再说", "暂不更新", "暂不", "我知道了"),
            requireVisibleFlag = true
        )
        if (popupClose != null) {
            recordTrace("关弹窗")
            performActionTarget(popupClose, preferGesture = popupClose.a11yNode == null)
            return
        }

        // 3) 已经在「我 / 我的」个人页：直接查找并点击「待收货」或「我的订单 / 全部 > / 订单」
        val directPendingOnProfile = findBestTarget(
            roots,
            ocr,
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
            performActionTarget(directPendingOnProfile, preferGesture = true)
            transitionTo(Phase.SCAN_ORDER_LIST, "正在进入待收货列表…")
            return
        }

        val orderLabels = buildList {
            add("我的订单")
            add("全部订单")
            add("查看全部订单")
            add("查看全部")
            if (joined.contains("我的订单") || hasOrderBar) {
                add("全部")
            }
            add("商城订单")
        }
        val myOrders = findBestTarget(
            roots,
            ocr,
            labels = orderLabels,
            minTopY = (realScreenHeight() * 0.08f).toInt(),
            maxBottomY = (realScreenHeight() * 0.84f).toInt(),
            requireVisibleFlag = false
        )
        if (myOrders != null) {
            navAttemptCount++
            recordTrace("点我的订单")
            updateStage("正在打开「我的订单」…")
            performActionTarget(myOrders, preferGesture = true)
            transitionTo(Phase.SCAN_ORDER_LIST, "正在进入我的订单列表…")
            return
        }

        if (onProfilePage || tappedProfileOnce) {
            val shortOrder = findBestTarget(
                roots,
                ocr,
                labels = listOf("订单"),
                minTopY = (realScreenHeight() * 0.12f).toInt(),
                maxBottomY = (realScreenHeight() * 0.78f).toInt(),
                requireVisibleFlag = false
            )
            if (shortOrder != null) {
                navAttemptCount++
                recordTrace("点订单")
                updateStage("正在打开「订单」…")
                performActionTarget(shortOrder, preferGesture = true)
                transitionTo(Phase.SCAN_ORDER_LIST, "正在进入订单列表…")
                return
            }
        }

        // 4) 仅在尚未进入「我」主页时，点击底栏右下角「我」
        if (isMallApp) {
            val onMallHome = !onProfilePage && (
                !tappedProfileOnce ||
                    joined.contains("抖音商城") ||
                    joined.contains("严选鲜食") ||
                    joined.contains("领券中心")
                )
            if (onMallHome && !tappedProfileOnce) {
                val profileTab = findBottomTab(roots, listOf("我", "我的"))
                if (profileTab != null) {
                    tappedProfileOnce = true
                    navAttemptCount++
                    recordTrace("点底栏我")
                    updateStage("正在点击底栏「我」…")
                    dispatchTap(profileTab.bounds.exactCenterX(), profileTab.bounds.exactCenterY())
                    return
                }
                val refTab = findBottomTab(roots, listOf("购物车", "消息", "发现"))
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
            if (!onProfilePage && !tappedProfileOnce) {
                val profileTab = findBottomTab(roots, listOf("我", "我的"))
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
                val mallTab = findBestTarget(
                    roots,
                    ocr,
                    labels = listOf("商城", "抖音商城"),
                    minTopY = (realScreenHeight() * 0.12f).toInt(),
                    requireVisibleFlag = false
                )
                if (mallTab != null) {
                    tappedMallOnce = true
                    navAttemptCount++
                    recordTrace("点商城")
                    updateStage("正在进入抖音商城…")
                    performActionTarget(mallTab, preferGesture = sameAsLastScreen)
                    return
                }
            }
        }

        // 5) 侧边栏菜单（三条杠）仅在抖音主 App 尝试一次；抖音商城独立版严禁点右上角抽屉
        if (!isMallApp && !tappedMenuOnce && navAttemptCount < 8) {
            val menuNode = findNodeByContentDesc(roots, listOf("更多", "菜单", "侧边栏", "功能菜单"))
            if (menuNode != null) {
                tappedMenuOnce = true
                navAttemptCount++
                recordTrace("点菜单")
                updateStage("正在展开侧边栏查找我的订单…")
                performClick(menuNode)
                return
            }
        }

        // 6) Lynx 画布未暴露节点时，主动触发端侧离线中文 OCR 识别当前屏幕
        if (ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            updateStage("正在识别「我」页面订单入口…")
            maybeRequestOcr(now)
        }

        stuckTicks++
        if (tappedProfileOnce && !onProfilePage && !hasBottomNav && lastLineCount == 0) {
            if (now - phaseEnteredAtMs > 26_000L) {
                stop(reason = "timeout", returnToParcly = true)
            }
            return
        }

        if ((onProfilePage || tappedProfileOnce) && !tappedPendingTab) {
            if (now - phaseEnteredAtMs > 26_000L) {
                stop(reason = "timeout", returnToParcly = true)
            }
            return
        }

        if (!hasBottomNav && !onProfilePage && !tappedProfileOnce && stuckTicks >= 3 && navAttemptCount < 10) {
            stuckTicks = 0
            navAttemptCount++
            recordTrace("返回")
            performBack()
        } else if (now - phaseEnteredAtMs > 26_000L) {
            stop(reason = "timeout", returnToParcly = true)
        }
    }

    private fun handleScanOrderList(roots: List<AccessibilityNodeInfo>, now: Long) {
        if (capturedCount >= MAX_ORDERS_PER_RUN) {
            stop(reason = "completed", returnToParcly = true)
            return
        }

        val ocr = freshOcr(now)
        val a11yLines = collectLines(roots)
        val lines = mergeLines(a11yLines, ocr?.lines.orEmpty())
        lastLineCount = lines.size
        val joined = lines.joinToString("\n")
        lastMatchedUiHints = DIAG_UI_KEYWORDS.filter { joined.contains(it) }
        val hasBottomNav = hasBottomNavShell(roots) || hasBottomNavInOcr(ocr)

        // 如果刚从「我」页点进来，页面还在切换或纯 Lynx 画布还没 OCR 完，先做 OCR 再判断，避免来回抖动
        val isOrderPage = looksLikeOrderListPage(lines, joined)
        if (!hasBottomNav && !isOrderPage && looksLikeLogisticsDetailPage(joined)) {
            transitionTo(Phase.WAIT_LOGISTICS, "正在读取物流详情…")
            return
        }

        if (hasBottomNav || (!isOrderPage && !tappedMoreWaitingPopup)) {
            if (ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (now - phaseEnteredAtMs) < 4_800L) {
                maybeRequestOcr(now)
                return
            }
            transitionTo(Phase.NAV_TO_ORDERS, "正在进入待收货列表…")
            return
        }

        // 若还在订单列表页但未切到「待收货」标签（如从「全部 >」进入），自动切到「待收货」
        if (!tappedPendingTab && isOrderPage) {
            val pendingTab = findBestTarget(
                roots,
                ocr,
                labels = listOf("待收货", "待收货/使用"),
                maxBottomY = (realScreenHeight() * 0.36f).toInt(),
                requireVisibleFlag = false
            )
            if (pendingTab != null) {
                tappedPendingTab = true
                recordTrace("切待收货")
                performActionTarget(pendingTab, preferGesture = true)
                phaseEnteredAtMs = now
                return
            }
        }

        if (joined.contains("暂无相关订单") || joined.contains("暂无订单") || joined.contains("还没有相关订单")) {
            stop(
                reason = if (capturedCount > 0) "completed" else "no_orders",
                returnToParcly = true
            )
            return
        }

        val textBoxes = collectTextWithBounds(roots) + (ocr?.textBoxes.orEmpty())

        // 1) 合并 A11y + OCR 查找所有「查看物流 / 物流详情」按钮
        val a11yLogistics = findAllNodesByLabel(
            roots,
            labels = listOf("查看物流", "物流详情", "物流信息", "查看进度"),
            minTopY = (realScreenHeight() * 0.12f).toInt(),
            requireVisibleFlag = false
        ).map { ActionTarget(it.label, it.bounds, it.node) }

        val ocrLogistics = if (ocr != null) {
            DouyinOcrHelper.findAllTargets(
                ocr,
                labels = listOf("查看物流", "物流详情", "物流信息", "查看进度"),
                minTopY = (realScreenHeight() * 0.12f).toInt()
            ).map { ActionTarget(it.first, it.second, null) }
        } else {
            emptyList()
        }

        val logisticsButtons = mergeTargets(a11yLogistics, ocrLogistics)
        tappedMoreWaitingPopup = false

        for (btn in logisticsButtons) {
            val goodsHint = inferNearbyGoodsTitle(btn.bounds, textBoxes)
            val sig = buildCardSignature(goodsHint, btn.bounds)
            val cy = btn.bounds.centerY()
            if (isCardAlreadyVisited(sig, goodsHint, cy)) continue

            markCardVisited(sig, goodsHint, cy)
            pendingGoodsHint = goodsHint
            logisticsSettleSeen = false
            forceGestureNextTap = false
            recordTrace("点查看物流")
            updateStage("正在读取第 ${capturedCount + 1} 个包裹物流…")
            performActionTarget(btn, preferGesture = true)
            transitionTo(Phase.WAIT_LOGISTICS, "正在打开物流详情…")
            return
        }

        // 仅当当前屏没有显式的「查看物流」按钮时，才尝试「更多」菜单或物流摘要条，
        // 避免同一张卡片点完「查看物流」返回后又把「更多 / 物流摘要条」再点一遍！
        if (logisticsButtons.isEmpty()) {
            val a11yMore = findAllNodesByLabel(
                roots,
                labels = listOf("更多"),
                minTopY = (realScreenHeight() * 0.16f).toInt(),
                requireVisibleFlag = false
            ).map { ActionTarget(it.label, it.bounds, it.node) }
            val ocrMore = if (ocr != null) {
                DouyinOcrHelper.findAllTargets(
                    ocr,
                    labels = listOf("更多"),
                    minTopY = (realScreenHeight() * 0.16f).toInt()
                ).map { ActionTarget(it.first, it.second, null) }
            } else {
                emptyList()
            }

            var tappedMore = false
            for (moreBtn in mergeTargets(a11yMore, ocrMore)) {
                val goodsHint = inferNearbyGoodsTitle(moreBtn.bounds, textBoxes)
                val sig = buildCardSignature(goodsHint, moreBtn.bounds)
                val cy = moreBtn.bounds.centerY()
                if (isCardAlreadyVisited(sig, goodsHint, cy)) continue

                markCardVisited(sig, goodsHint, cy)
                pendingGoodsHint = goodsHint
                tappedMoreWaitingPopup = true
                tappedMore = true
                forceGestureNextTap = false
                recordTrace("点更多")
                performActionTarget(moreBtn, preferGesture = true)
                return
            }

            if (!tappedMore) {
                val previewTargets = mergeTargets(
                    findLogisticsPreviewNodes(roots).map { ActionTarget(it.label, it.bounds, it.node) },
                    findLogisticsPreviewTargetsInOcr(ocr)
                )
                for (preview in previewTargets) {
                    val goodsHint = inferNearbyGoodsTitle(preview.bounds, textBoxes)
                    val sig = buildCardSignature(goodsHint, preview.bounds)
                    val cy = preview.bounds.centerY()
                    if (isCardAlreadyVisited(sig, goodsHint, cy)) continue

                    markCardVisited(sig, goodsHint, cy)
                    pendingGoodsHint = goodsHint
                    logisticsSettleSeen = false
                    recordTrace("点物流条")
                    updateStage("正在点开第 ${capturedCount + 1} 个包裹轨迹…")
                    performActionTarget(preview, preferGesture = true)
                    transitionTo(Phase.WAIT_LOGISTICS, "正在打开物流详情…")
                    return
                }
            }
        }

        // 4) 当前画面没找到任何可点按钮前，若还没跑过 OCR（API 30+），先识别一次再决定是否翻页
        if (ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            maybeRequestOcr(now)
            return
        }

        // 5) 检查是否到达列表底部
        val reachedEnd = joined.contains("没有更多") ||
            joined.contains("已经到底") ||
            joined.contains("猜你喜欢") ||
            joined.contains("为你推荐")
        val fp = joined.hashCode()
        if (reachedEnd || scrollCount >= MAX_SCROLL_PAGES || (scrollCount > 0 && fp == lastListFingerprint)) {
            stop(reason = "completed", returnToParcly = true)
            return
        }

        // 6) 向下翻页扫描更多待收货包裹
        lastListFingerprint = fp
        scrollCount++
        visitedCenterYsOnPage.clear()
        recordTrace("翻页$scrollCount")
        updateStage("正在向下翻页扫描（第 ${scrollCount + 1} 页）…")
        performSwipeUp()
        phaseEnteredAtMs = now
    }

    private fun handleWaitLogistics(roots: List<AccessibilityNodeInfo>, now: Long) {
        val ocr = freshOcr(now)
        val a11yLines = collectLines(roots)
        val lines = mergeLines(a11yLines, ocr?.lines.orEmpty())
        lastLineCount = lines.size
        val joined = lines.joinToString("\n")

        val isLogistics = looksLikeLogisticsDetailPage(joined)
        val hasWaybill = WAYBILL_HINT_REGEX.containsMatchIn(joined)

        if (isLogistics) {
            // 若还没拿到运单号且未执行 OCR，先补一次离线 OCR 读出 Lynx 画布上的运单号与取件码
            if (!hasWaybill && ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (now - phaseEnteredAtMs) < 3_800L) {
                maybeRequestOcr(now)
                return
            }
            if (!logisticsSettleSeen && (now - phaseEnteredAtMs) < 1_400L) {
                logisticsSettleSeen = true
                return
            }
            recordTrace("抓物流")
            captureCurrentLogistics(lines)
            performBack()
            transitionTo(Phase.RETURNING_TO_LIST, "已读取 $capturedCount 个包裹，返回列表…")
            return
        }

        if (ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (now - phaseEnteredAtMs) < 4_600L) {
            maybeRequestOcr(now)
            return
        }

        if (now - phaseEnteredAtMs > 5_800L) {
            if (!looksLikeOrderListPage(lines, joined)) {
                performBack()
            }
            transitionTo(Phase.RETURNING_TO_LIST, "跳过非物流页，继续下一单…")
        }
    }

    private fun handleReturningToList(roots: List<AccessibilityNodeInfo>, now: Long) {
        val ocr = freshOcr(now)
        val lines = mergeLines(collectLines(roots), ocr?.lines.orEmpty())
        val joined = lines.joinToString("\n")

        if (!hasBottomNavShell(roots) && !hasBottomNavInOcr(ocr) && looksLikeOrderListPage(lines, joined)) {
            transitionTo(Phase.SCAN_ORDER_LIST, "已抓取 $capturedCount 个，继续扫描…")
            return
        }

        if (ocr == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (now - phaseEnteredAtMs) < 2_200L) {
            maybeRequestOcr(now)
            return
        }

        if (now - phaseEnteredAtMs > 2_300L) {
            performBack()
            phaseEnteredAtMs = now
        }
        if (now - phaseEnteredAtMs > 4_800L) {
            transitionTo(Phase.NAV_TO_ORDERS, "重新定位我的订单页…")
        }
    }

    private fun captureCurrentLogistics(lines: List<String>) {
        val enriched = mutableListOf<String>()
        if (pendingGoodsHint.isNotBlank() && lines.none { it.contains(pendingGoodsHint) }) {
            enriched.add(pendingGoodsHint)
        }
        enriched.addAll(lines)

        // 本次同步会话内同一运单号只入队一次，杜绝重复触发
        val wb = WAYBILL_HINT_REGEX.find(enriched.joinToString("\n"))?.value?.uppercase()
        if (wb != null && !capturedWaybills.add(wb)) {
            pendingGoodsHint = ""
            return
        }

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

    private fun freshOcr(now: Long): DouyinOcrHelper.OcrSnapshot? {
        val snap = latestOcr ?: return null
        if (snap.timestampMs <= lastActionAtMs + 400L) return null
        if (now - snap.timestampMs > 2_600L) return null
        return snap
    }

    private fun invalidateOcrAfterAction() {
        lastActionAtMs = System.currentTimeMillis()
        latestOcr = null
    }

    private fun maybeRequestOcr(now: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        if (ocrInFlight) return
        if (now - lastActionAtMs < 650L) return
        if (now - lastOcrRequestAtMs < 1_150L) return

        ocrInFlight = true
        lastOcrRequestAtMs = now
        DouyinOcrHelper.captureAndRecognize(
            service = service,
            targetScreenWidth = realScreenWidth(),
            targetScreenHeight = realScreenHeight()
        ) { snapshot, errCode ->
            ocrInFlight = false
            if (errCode != 0) {
                lastOcrErrorCode = errCode
            }
            if (snapshot != null && isRunning) {
                latestOcr = snapshot
                recordTrace("OCR${snapshot.lines.size}")
                mainHandler.post {
                    if (isRunning) {
                        runCatching { onTick() }
                    }
                }
            }
        }
    }

    private fun mergeLines(a: List<String>, b: List<String>): List<String> {
        if (b.isEmpty()) return a
        if (a.isEmpty()) return b
        val out = LinkedHashSet<String>(a.size + b.size)
        out.addAll(a)
        out.addAll(b)
        return out.toList()
    }

    private fun mergeTargets(primary: List<ActionTarget>, secondary: List<ActionTarget>): List<ActionTarget> {
        if (secondary.isEmpty()) return primary
        if (primary.isEmpty()) return secondary
        val out = primary.toMutableList()
        for (cand in secondary) {
            val dup = out.any { existing ->
                kotlin.math.abs(existing.bounds.centerY() - cand.bounds.centerY()) < 42 &&
                    kotlin.math.abs(existing.bounds.centerX() - cand.bounds.centerX()) < 80
            }
            if (!dup) out.add(cand)
        }
        return out.sortedBy { it.bounds.top }
    }

    private fun findBestTarget(
        roots: List<AccessibilityNodeInfo>,
        ocr: DouyinOcrHelper.OcrSnapshot?,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE,
        requireVisibleFlag: Boolean = false
    ): ActionTarget? {
        val a11y = findBestClickableText(
            roots,
            labels = labels,
            minTopY = minTopY,
            maxBottomY = maxBottomY,
            requireVisibleFlag = requireVisibleFlag
        )
        if (a11y != null) {
            return ActionTarget(a11y.label, a11y.bounds, a11y.node)
        }
        if (ocr != null) {
            val hit = DouyinOcrHelper.findBestTarget(
                ocr,
                labels = labels,
                minTopY = minTopY,
                maxBottomY = maxBottomY
            )
            if (hit != null) {
                return ActionTarget(hit.first, hit.second, null)
            }
        }
        return null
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
        invalidateOcrAfterAction()
        updateStage(message)
    }

    private fun updateStage(message: String) {
        stageText = message
        overlay.update("抖音同步中 · $message")
        DouyinCaptureQueue.notifyAutoSyncState(currentStateMap())
    }

    /** 聚合所有属于抖音的应用窗口根节点并强制 refresh() */
    private fun getActiveDouyinRoots(): List<AccessibilityNodeInfo> {
        val result = mutableListOf<AccessibilityNodeInfo>()
        val seenWindowIds = HashSet<Int>()

        val active = service.rootInActiveWindow
        if (active != null && active.packageName?.toString().orEmpty() in DouyinCaptureQueue.DOUYIN_PACKAGES) {
            runCatching { active.refresh() }
            result.add(active)
            seenWindowIds.add(active.windowId)
        }

        val windows = runCatching { service.windows }.getOrNull() ?: return result
        for (w in windows) {
            if (w.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
            val root = w.root ?: continue
            val pkg = root.packageName?.toString().orEmpty()
            if (pkg in DouyinCaptureQueue.DOUYIN_PACKAGES && seenWindowIds.add(root.windowId)) {
                runCatching { root.refresh() }
                result.add(root)
            }
        }
        return result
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

    private fun nodeLabels(node: AccessibilityNodeInfo): List<String> {
        val out = ArrayList<String>(3)
        node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() }?.let(out::add)
        node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() }?.let(out::add)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            node.stateDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() }?.let(out::add)
        }
        return out
    }

    private fun hasBottomNavShell(roots: List<AccessibilityNodeInfo>): Boolean {
        val bottomThreshold = (realScreenHeight() * 0.78f).toInt()
        val navKeywords = listOf("发现", "消息", "购物车", "我", "我的", "首页", "朋友", "商城")
        val hits = HashSet<String>()

        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64 || hits.size >= 2) return
            val labels = nodeLabels(node)
            val matched = if (labels.isEmpty()) null else {
                navKeywords.firstOrNull { kw -> labels.any { matchesLabel(it, kw) } }
            }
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
        for (root in roots) {
            dfs(root, 0)
            if (hits.size >= 2) break
        }
        return hits.size >= 2
    }

    private fun hasBottomNavInOcr(ocr: DouyinOcrHelper.OcrSnapshot?): Boolean {
        if (ocr == null) return false
        val bottomThreshold = (realScreenHeight() * 0.84f).toInt()
        val navKeywords = listOf("首页", "发现", "消息", "购物车")
        val hits = HashSet<String>()
        for (line in ocr.lineItems) {
            if (line.bounds.top < bottomThreshold) continue
            for (kw in navKeywords) {
                if (line.text.contains(kw)) hits.add(kw)
            }
        }
        return hits.size >= 2
    }

    private fun looksLikeOrderListPage(lines: List<String>, joined: String): Boolean {
        val tabs = listOf("全部", "待支付", "待付款", "待发货", "待收货", "待评价", "售后")
        val tabHits = tabs.count { t -> lines.any { matchesLabel(it, t) } }
        if (tabHits >= 3) return true
        return (joined.contains("我的订单") || joined.contains("搜索我的订单")) &&
            (joined.contains("待收货") || joined.contains("查看物流"))
    }

    private fun looksLikeLogisticsDetailPage(joined: String): Boolean {
        val hasOrderBar = joined.contains("待支付") || joined.contains("待付款")
        if ((hasOrderBar && joined.contains("待发货")) ||
            (joined.contains("购物车") && joined.contains("发现")) ||
            joined.contains("我的资产")
        ) {
            return false
        }
        if (WAYBILL_HINT_REGEX.containsMatchIn(joined)) return true
        val strongAnchors = listOf("物流详情", "物流跟踪", "运单号", "快递单号", "官方物流", "取件码", "签收")
        val hits = strongAnchors.count { joined.contains(it) }
        return hits >= 2 || (hits >= 1 && (joined.contains("复制") || joined.contains("快递") || joined.contains("速递") || joined.contains("驿站")))
    }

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

    private fun collectLines(roots: List<AccessibilityNodeInfo>): List<String> {
        val out = LinkedHashSet<String>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64 || out.size >= 400) return
            for (l in nodeLabels(node)) {
                if (l.length <= 220) out.add(l)
            }
            for (i in 0 until node.childCount) {
                dfs(node.getChild(i), depth + 1)
            }
        }
        for (root in roots) {
            dfs(root, 0)
        }
        return out.toList()
    }

    private fun collectTextWithBounds(roots: List<AccessibilityNodeInfo>): List<Pair<String, Rect>> {
        val out = mutableListOf<Pair<String, Rect>>()
        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64 || out.size >= 400) return
            val label = nodeLabels(node).firstOrNull()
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
        for (root in roots) {
            dfs(root, 0)
        }
        return out
    }

    private fun inferNearbyGoodsTitle(btnBounds: Rect, textBoxes: List<Pair<String, Rect>>): String {
        val topOffset = (realScreenHeight() * 0.32f).toInt().coerceAtLeast(640)
        val topBound = (btnBounds.top - topOffset).coerceAtLeast(120)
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
        return "P|$scrollCount|${bounds.centerY() / 220}"
    }

    private fun isCardAlreadyVisited(sig: String, goodsHint: String, centerY: Int): Boolean {
        if (goodsHint.isNotBlank() && sig in visitedCardSignatures) return true
        return visitedCenterYsOnPage.any { kotlin.math.abs(it - centerY) < 180 }
    }

    private fun markCardVisited(sig: String, goodsHint: String, centerY: Int) {
        if (goodsHint.isNotBlank()) {
            visitedCardSignatures.add(sig)
        }
        visitedCenterYsOnPage.add(centerY)
    }

    private fun findBottomTab(
        roots: List<AccessibilityNodeInfo>,
        labels: List<String>
    ): ClickableCandidate? {
        val minTopY = (realScreenHeight() * 0.78f).toInt()
        val matches = findAllNodesByLabel(
            roots,
            labels = labels,
            minTopY = minTopY,
            requireVisibleFlag = false
        )
        if (matches.isEmpty()) return null
        return matches.maxByOrNull { it.bounds.centerX() }
    }

    private fun findBestClickableText(
        roots: List<AccessibilityNodeInfo>,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE,
        requireVisibleFlag: Boolean = false
    ): ClickableCandidate? {
        val matches = findAllNodesByLabel(
            roots,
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
        roots: List<AccessibilityNodeInfo>,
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
            val texts = nodeLabels(node)
            val hit = if (texts.isEmpty()) null else {
                labels.firstOrNull { label -> texts.any { matchesLabel(it, label) } }
            }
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
        for (root in roots) {
            dfs(root, 0)
        }
        return out.sortedBy { it.bounds.top }
    }

    private fun findLogisticsPreviewNodes(roots: List<AccessibilityNodeInfo>): List<ClickableCandidate> {
        val minY = (realScreenHeight() * 0.16f).toInt()
        val maxY = (realScreenHeight() * 0.86f).toInt()
        val keywords = listOf("运输中", "派送中", "正在派件", "待取件", "已到达", "已揽收", "已发出")
        val out = mutableListOf<ClickableCandidate>()

        fun dfs(node: AccessibilityNodeInfo?, depth: Int) {
            if (node == null || depth > 64) return
            val label = nodeLabels(node).firstOrNull().orEmpty()
            if (label.length in 6..80 && keywords.any { label.contains(it) }) {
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
        for (root in roots) {
            dfs(root, 0)
        }
        return out.sortedBy { it.bounds.top }
    }

    private fun findLogisticsPreviewTargetsInOcr(ocr: DouyinOcrHelper.OcrSnapshot?): List<ActionTarget> {
        if (ocr == null) return emptyList()
        val minY = (realScreenHeight() * 0.16f).toInt()
        val maxY = (realScreenHeight() * 0.86f).toInt()
        val keywords = listOf("运输中", "派送中", "正在派件", "待取件", "已到达", "已揽收", "已发出")
        val out = mutableListOf<ActionTarget>()
        for (line in ocr.lineItems) {
            if (line.bounds.top in minY..maxY &&
                line.text.length in 4..80 &&
                keywords.any { line.text.contains(it) } &&
                line.bounds.width() > 120
            ) {
                out.add(ActionTarget(line.text, line.bounds, null))
            }
        }
        return out.sortedBy { it.bounds.top }
    }

    private fun findNodeByContentDesc(
        roots: List<AccessibilityNodeInfo>,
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
        for (root in roots) {
            dfs(root, 0)
            if (found != null) break
        }
        return found
    }

    private fun performActionTarget(target: ActionTarget, preferGesture: Boolean = false) {
        if (target.a11yNode == null || preferGesture || forceGestureNextTap) {
            dispatchTap(target.bounds.exactCenterX(), target.bounds.exactCenterY())
            return
        }
        clickNodeOrGesture(target.a11yNode, target.bounds)
    }

    private fun performClick(target: ClickableCandidate, preferGesture: Boolean = false) {
        if (preferGesture || forceGestureNextTap) {
            dispatchTap(target.bounds.exactCenterX(), target.bounds.exactCenterY())
            return
        }
        clickNodeOrGesture(target.node, target.bounds)
    }

    private fun clickNodeOrGesture(node: AccessibilityNodeInfo, bounds: Rect) {
        invalidateOcrAfterAction()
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

    private fun performBack() {
        invalidateOcrAfterAction()
        service.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
    }

    private fun dispatchTap(x: Float, y: Float) {
        val maxW = realScreenWidth().toFloat()
        val maxH = realScreenHeight().toFloat()
        if (x <= 1f || y <= 1f) return
        invalidateOcrAfterAction()
        val clampedX = x.coerceIn(2f, maxW - 2f)
        val clampedY = y.coerceIn(2f, maxH - 2f)
        val path = Path().apply { moveTo(clampedX, clampedY) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 80L)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        service.dispatchGesture(gesture, null, null)
    }

    private fun performSwipeUp() {
        invalidateOcrAfterAction()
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

        private val DIAG_UI_KEYWORDS = listOf(
            "我",
            "发现",
            "购物车",
            "我的订单",
            "全部订单",
            "待支付",
            "待付款",
            "待发货",
            "待收货",
            "查看物流",
            "物流详情"
        )

        private val LEADING_BADGE_REGEX = Regex("^[0-9+\\s]+")

        private val WAYBILL_HINT_REGEX = Regex(
            "(?:SF|YT|JT|JD(?:VA|VB|VC|V|00)?|DPK)\\d{9,15}|\\b(?:7[5-9]|43|46|31|55|98)\\d{10,14}\\b",
            RegexOption.IGNORE_CASE
        )
    }
}
