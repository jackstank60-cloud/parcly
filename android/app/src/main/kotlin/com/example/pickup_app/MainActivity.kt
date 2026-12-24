package com.example.pickup_app

import android.content.ComponentName
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import android.text.TextUtils
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

class MainActivity : FlutterActivity() {
    private val WEBVIEW_HOOK_CHANNEL = "com.example.pickup_app/webview_hook"
    private val POWER_CHANNEL = "com.example.pickup_app/power"
    private val DOUYIN_CAPTURE_CHANNEL = "com.example.pickup_app/douyin_capture"

    private var douyinChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // WebView 原生桥接：document-start JS 注入 + 保留安全属性的 Cookie 写入
        val hookChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WEBVIEW_HOOK_CHANNEL)
        hookChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setCookie" -> {
                    val url = call.argument<String>("url")
                    val cookie = call.argument<String>("cookie")
                    if (url != null && cookie != null) {
                        try {
                            val cm = android.webkit.CookieManager.getInstance()
                            val flush = call.argument<Boolean>("flush") ?: true
                            cm.setCookie(url, cookie)
                            if (flush) cm.flush()
                            result.success(true)
                        } catch (e: Throwable) {
                            android.util.Log.w("PddHook", "setCookie failed: $e")
                            result.success(false)
                        }
                    } else {
                        result.error("INVALID_ARGS", "url and cookie required", null)
                    }
                }
                "flushCookies" -> {
                    android.webkit.CookieManager.getInstance().flush()
                    result.success(true)
                }
                "installDocumentStartHook" -> {
                    val identifier = (call.argument<Number>("identifier"))?.toLong()
                    val script = call.argument<String>("script")
                    // origins 必须由调用方显式声明白名单；缺省为空集合（脚本不生效），避免默认放行所有站点
                    val origins = call.argument<List<String>>("origins") ?: emptyList<String>()

                    if (identifier != null && script != null) {
                        try {
                            val webView = WebViewFlutterAndroidExternalApi.getWebView(flutterEngine, identifier)
                            if (webView != null && WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                                WebViewCompat.addDocumentStartJavaScript(
                                    webView,
                                    script,
                                    origins.toSet()
                                )
                                android.util.Log.i("PddHook", "Successfully installed document-start script on webview $identifier")
                                result.success(true)
                            } else {
                                android.util.Log.w("PddHook", "WebView null or DOCUMENT_START_SCRIPT unsupported on webview $identifier")
                                result.success(false)
                            }
                        } catch (e: Throwable) {
                            android.util.Log.e("PddHook", "Error installing document-start script: $e")
                            result.success(false)
                        }
                    } else {
                        result.error("INVALID_ARGS", "identifier and script required", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // 电池优化豁免：状态查询 + 系统授权弹窗（保活设置页使用）
        val powerChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, POWER_CHANNEL)
        powerChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isIgnoringBatteryOptimizations" -> result.success(isIgnoringBatteryOptimizations())
                "requestIgnoreBatteryOptimizations" -> {
                    if (!isIgnoringBatteryOptimizations()) {
                        try {
                            startActivity(
                                Intent(
                                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                    Uri.parse("package:$packageName")
                                )
                            )
                        } catch (e: Throwable) {
                            // 部分 ROM 不支持带包名的直接申请，退回电池优化列表
                            try {
                                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            } catch (_: Throwable) {}
                        }
                    }
                    result.success(isIgnoringBatteryOptimizations())
                }
                else -> result.notImplemented()
            }
        }

        // 抖音商城端侧采集通道：权限状态、一键自动同步、系统设置跳转、开关配置与事件排空
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOUYIN_CAPTURE_CHANNEL)
        douyinChannel = channel
        DouyinCaptureQueue.onPendingAvailable = {
            runCatching { channel.invokeMethod("onPendingCapturesAvailable", null) }
        }
        DouyinCaptureQueue.onAutoSyncStateChanged = { payload ->
            runCatching { channel.invokeMethod("onAutoSyncStateChanged", payload) }
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getPermissionsStatus" -> {
                    result.success(
                        mapOf(
                            "accessibilityEnabled" to isDouyinAccessibilityEnabled(),
                            "notificationListenerEnabled" to isNotificationListenerEnabled(),
                            "overlayEnabled" to Settings.canDrawOverlays(this),
                            "pendingCount" to DouyinCaptureQueue.pendingCount(this)
                        )
                    )
                }
                "startAutoSync" -> {
                    val svc = DouyinAccessibilityService.instance
                    if (svc == null) {
                        result.success(
                            mapOf(
                                "started" to false,
                                "reason" to if (isDouyinAccessibilityEnabled()) "service_starting" else "accessibility_disabled"
                            )
                        )
                    } else {
                        result.success(svc.startAutoSync())
                    }
                }
                "stopAutoSync" -> {
                    result.success(DouyinAccessibilityService.instance?.stopAutoSync() == true)
                }
                "getAutoSyncState" -> {
                    result.success(
                        DouyinAccessibilityService.instance?.getAutoSyncState() ?: mapOf(
                            "running" to false,
                            "capturedCount" to 0,
                            "stageText" to ""
                        )
                    )
                }
                "updateCaptureConfig" -> {
                    DouyinCaptureQueue.updateConfig(
                        context = this,
                        autoSilent = call.argument<Boolean>("autoSilent"),
                        floatingBall = call.argument<Boolean>("floatingBall"),
                        notificationCapture = call.argument<Boolean>("notificationCapture")
                    )
                    result.success(true)
                }
                "drainPendingCaptures" -> {
                    result.success(DouyinCaptureQueue.drainAllJson(this))
                }
                "openAccessibilitySettings" -> {
                    openSystemSettings(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                    result.success(true)
                }
                "openNotificationListenerSettings" -> {
                    openSystemSettings(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                    result.success(true)
                }
                "openOverlaySettings" -> {
                    try {
                        val intent = Intent(
                            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:$packageName")
                        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                    } catch (_: Throwable) {
                        openSystemSettings(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                    }
                    result.success(true)
                }
                "openDouyinApp" -> {
                    result.success(launchDouyinMallOrApp())
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        DouyinCaptureQueue.onPendingAvailable = null
        DouyinCaptureQueue.onAutoSyncStateChanged = null
        douyinChannel = null
        super.onDestroy()
    }

    private fun openSystemSettings(action: String) {
        try {
            startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: Throwable) {
            try {
                startActivity(Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: Throwable) {}
        }
    }

    private fun isDouyinAccessibilityEnabled(): Boolean {
        if (DouyinAccessibilityService.instance != null) return true
        val expected = ComponentName(this, DouyinAccessibilityService::class.java).flattenToString()
        val expectedShort = ComponentName(this, DouyinAccessibilityService::class.java).flattenToShortString()
        val enabledServices = Settings.Secure.getString(
            contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false
        val splitter = TextUtils.SimpleStringSplitter(':')
        splitter.setString(enabledServices)
        while (splitter.hasNext()) {
            val s = splitter.next()
            if (s.equals(expected, ignoreCase = true) || s.equals(expectedShort, ignoreCase = true)) {
                return true
            }
        }
        return false
    }

    private fun isNotificationListenerEnabled(): Boolean {
        if (DouyinNotificationListenerService.isConnected) return true
        val flat = Settings.Secure.getString(
            contentResolver,
            "enabled_notification_listeners"
        ) ?: return false
        val expected = ComponentName(this, DouyinNotificationListenerService::class.java).flattenToString()
        val expectedShort = ComponentName(this, DouyinNotificationListenerService::class.java).flattenToShortString()
        return flat.split(':').any {
            it.equals(expected, ignoreCase = true) || it.equals(expectedShort, ignoreCase = true)
        }
    }

    private fun launchDouyinMallOrApp(): Boolean {
        val preferredPackages = listOf(
            "com.ss.android.ugc.livelite",  // 优先抖音商城版
            "com.ss.android.ugc.aweme",     // 其次抖音主 App
            "com.ss.android.ugc.aweme.lite" // 抖音极速版
        )
        for (pkg in preferredPackages) {
            val launchIntent = packageManager.getLaunchIntentForPackage(pkg)
            if (launchIntent != null) {
                return try {
                    launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    startActivity(launchIntent)
                    true
                } catch (_: Throwable) {
                    false
                }
            }
        }
        return try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse("snssdk1128://"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }
}

