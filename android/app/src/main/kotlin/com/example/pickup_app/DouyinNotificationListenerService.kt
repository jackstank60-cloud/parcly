package com.example.pickup_app

import android.app.Notification
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * 抖音发货/到件推送与末端取件码通知监听服务（纯本地、零网络）。
 *
 * 仅在用户在系统「通知使用权」授权且 Parcly 内开关开启时运行：
 * - 抖音 / 抖音商城 / 抖音极速版通知 → 标记为 douyin_notification，用于创建或更新抖音包裹；
 * - 菜鸟 / 微信 / 支付宝 / 短信取件通知 → 标记为 pickup_notification，用于为已有在途抖音包裹补全取件码。
 */
class DouyinNotificationListenerService : NotificationListenerService() {

    override fun onListenerConnected() {
        super.onListenerConnected()
        isConnected = true
    }

    override fun onListenerDisconnected() {
        super.onListenerDisconnected()
        isConnected = false
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        if (!DouyinCaptureQueue.isNotificationCaptureEnabled(this)) return

        val pkg = sbn.packageName.orEmpty()
        if (pkg.isBlank() || pkg == packageName) return

        val isDouyin = pkg in DouyinCaptureQueue.DOUYIN_PACKAGES
        val isPickupSource = !isDouyin && isWatchedPickupPackage(pkg)
        if (!isDouyin && !isPickupSource) return

        val extras = sbn.notification?.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty().trim()
        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty().trim()
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString().orEmpty().trim()
        val subText = extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString().orEmpty().trim()
        val ticker = sbn.notification?.tickerText?.toString().orEmpty().trim()

        val combined = listOf(title, bigText.ifBlank { text }, subText, ticker)
            .filter { it.isNotBlank() }
            .distinct()
            .joinToString("\n")

        if (combined.isBlank() || !isRelevantText(combined)) return

        val source = if (isDouyin) "douyin_notification" else "pickup_notification"
        DouyinCaptureQueue.enqueue(
            context = this,
            source = source,
            packageName = pkg,
            text = combined
        )
    }

    private fun isWatchedPickupPackage(pkg: String): Boolean {
        if (pkg in WATCHED_PICKUP_PACKAGES) return true
        val lower = pkg.lowercase()
        return lower.contains("mms") || lower.contains("sms") || lower.contains("messaging")
    }

    private fun isRelevantText(text: String): Boolean {
        return RELEVANT_KEYWORDS.any { text.contains(it) }
    }

    companion object {
        private val WATCHED_PICKUP_PACKAGES = setOf(
            "com.cainiao.wireless",
            "com.tencent.mm",
            "com.eg.android.AlipayGphone",
            "com.android.mms",
            "com.google.android.apps.messaging",
            "com.miui.mms",
            "com.huawei.mms",
            "com.hihonor.mms",
            "com.samsung.android.messaging",
            "com.coloros.mms",
            "com.oneplus.mms",
            "com.vivo.message"
        )

        private val RELEVANT_KEYWORDS = listOf(
            "取件码",
            "提货码",
            "取货码",
            "驿站",
            "货架",
            "已代收",
            "已签收",
            "运单号",
            "快递单号",
            "物流单号",
            "已发货",
            "丰巢",
            "兔喜",
            "快递柜",
            "自提点",
            "派送中",
            "已到达",
            "包裹"
        )

        @Volatile
        var isConnected: Boolean = false
            private set
    }
}
