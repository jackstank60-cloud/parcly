package com.example.pickup_app

import android.content.Context
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject

/**
 * 抖音端侧采集持久化配置与环形事件队列。
 *
 * 采用「落盘入队 + 轻量唤醒 Flutter 排空」模式：
 * - App 进程在后台或被回收时，无障碍/通知服务捕获的事件安全落盘，不丢失；
 * - App 前台存活时发出唤醒信号，由 Flutter 侧统一 drain 并交纯 Dart 解析器入库。
 */
object DouyinCaptureQueue {
    private const val PREFS_NAME = "parcly_douyin_capture_v1"
    private const val KEY_QUEUE = "pending_events_json"
    private const val KEY_AUTO_SILENT = "cfg_auto_silent"
    private const val KEY_FLOATING_BALL = "cfg_floating_ball"
    private const val KEY_NOTIFICATION = "cfg_notification"
    private const val MAX_QUEUE_SIZE = 50
    private const val DEDUP_WINDOW_MS = 15_000L

    val DOUYIN_PACKAGES: Set<String> = setOf(
        "com.ss.android.ugc.aweme",      // 抖音
        "com.ss.android.ugc.livelite",   // 抖音商城版
        "com.ss.android.ugc.aweme.lite"  // 抖音极速版
    )

    private val lock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var lastEnqueuedHash: Int = 0

    @Volatile
    private var lastEnqueuedAtMs: Long = 0L

    @Volatile
    var onPendingAvailable: (() -> Unit)? = null

    @Volatile
    var onAutoSyncStateChanged: ((Map<String, Any?>) -> Unit)? = null

    fun notifyAutoSyncState(payload: Map<String, Any?>) {
        val listener = onAutoSyncStateChanged ?: return
        mainHandler.post { runCatching { listener.invoke(payload) } }
    }

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun isAutoSilentEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_AUTO_SILENT, true)

    fun isFloatingBallEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_FLOATING_BALL, false)

    fun isNotificationCaptureEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_NOTIFICATION, true)

    fun updateConfig(
        context: Context,
        autoSilent: Boolean?,
        floatingBall: Boolean?,
        notificationCapture: Boolean?
    ) {
        val editor = prefs(context).edit()
        if (autoSilent != null) editor.putBoolean(KEY_AUTO_SILENT, autoSilent)
        if (floatingBall != null) editor.putBoolean(KEY_FLOATING_BALL, floatingBall)
        if (notificationCapture != null) editor.putBoolean(KEY_NOTIFICATION, notificationCapture)
        editor.apply()
        DouyinAccessibilityService.instance?.refreshFloatingBallVisibility()
    }

    /**
     * 入队一条原始采集事件；短时间内完全相同的文本指纹自动去重。
     * 返回 true 表示已入队，false 表示因重复被忽略。
     */
    fun enqueue(
        context: Context,
        source: String,
        packageName: String,
        lines: List<String> = emptyList(),
        text: String = "",
        force: Boolean = false
    ): Boolean {
        val now = System.currentTimeMillis()
        val fingerprintSource = buildString {
            append(source)
            append('|')
            append(packageName)
            append('|')
            if (lines.isNotEmpty()) {
                append(lines.joinToString("\n"))
            } else {
                append(text)
            }
        }
        val hash = fingerprintSource.hashCode()

        synchronized(lock) {
            if (!force && hash == lastEnqueuedHash && (now - lastEnqueuedAtMs) < DEDUP_WINDOW_MS) {
                return false
            }
            lastEnqueuedHash = hash
            lastEnqueuedAtMs = now

            val p = prefs(context)
            val existingRaw = p.getString(KEY_QUEUE, "[]") ?: "[]"
            val arr = runCatching { JSONArray(existingRaw) }.getOrElse { JSONArray() }

            val item = JSONObject().apply {
                put("source", source)
                put("packageName", packageName)
                put("timestampMs", now)
                put("text", text)
                val linesArr = JSONArray()
                for (l in lines) linesArr.put(l)
                put("lines", linesArr)
            }
            arr.put(item)

            // 超过上限时丢弃最旧记录，保持有界存储
            val trimmed = if (arr.length() > MAX_QUEUE_SIZE) {
                val next = JSONArray()
                val start = arr.length() - MAX_QUEUE_SIZE
                for (i in start until arr.length()) {
                    next.put(arr.get(i))
                }
                next
            } else {
                arr
            }

            p.edit().putString(KEY_QUEUE, trimmed.toString()).apply()
        }

        val listener = onPendingAvailable
        if (listener != null) {
            mainHandler.post { runCatching { listener.invoke() } }
        }
        return true
    }

    /** 原子读取并清空全部待消费采集事件，返回 JSON 数组字符串。 */
    fun drainAllJson(context: Context): String {
        synchronized(lock) {
            val p = prefs(context)
            val raw = p.getString(KEY_QUEUE, "[]") ?: "[]"
            if (raw != "[]") {
                p.edit().putString(KEY_QUEUE, "[]").apply()
            }
            return raw
        }
    }

    fun pendingCount(context: Context): Int {
        synchronized(lock) {
            val raw = prefs(context).getString(KEY_QUEUE, "[]") ?: "[]"
            return runCatching { JSONArray(raw).length() }.getOrDefault(0)
        }
    }
}
