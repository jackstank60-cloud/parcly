package com.example.pickup_app

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView

/**
 * 自动同步抖音订单时的顶部状态悬浮条（仅在用户已授予悬浮窗权限时展示；
 * 未授悬浮窗权限时自动降级静默，不阻断自动同步流程）。
 */
class DouyinSyncOverlay(
    private val context: Context,
    private val onStopClick: () -> Unit
) {
    private val windowManager =
        context.getSystemService(Context.WINDOW_SERVICE) as WindowManager

    private var rootView: LinearLayout? = null
    private var statusView: TextView? = null

    fun show(statusText: String) {
        if (!Settings.canDrawOverlays(context)) return

        val existingStatus = statusView
        if (rootView != null && existingStatus != null) {
            existingStatus.text = statusText
            return
        }

        val density = context.resources.displayMetrics.density
        val padH = (12 * density).toInt()
        val padV = (8 * density).toInt()

        val container = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(padH, padV, padH, padV)
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = 999f * density
                setColor(Color.parseColor("#E6161823"))
                setStroke((1 * density).toInt(), Color.parseColor("#44FFFFFF"))
            }
            elevation = 8 * density
        }

        val label = TextView(context).apply {
            text = statusText
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            maxLines = 1
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = (context.resources.displayMetrics.widthPixels * 0.66f).toInt()
        }

        val stopBtn = TextView(context).apply {
            text = "停止"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            maxLines = 1
            isSingleLine = true
            setPadding((10 * density).toInt(), (4 * density).toInt(), (10 * density).toInt(), (4 * density).toInt())
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = 999f * density
                setColor(Color.parseColor("#FFFE2C55"))
            }
            setOnClickListener { onStopClick() }
        }

        val divider = View(context).apply {
            layoutParams = LinearLayout.LayoutParams((10 * density).toInt(), 1)
        }

        container.addView(label)
        container.addView(divider)
        container.addView(stopBtn)

        val overlayType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            overlayType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            y = (42 * density).toInt()
        }

        runCatching {
            windowManager.addView(container, params)
            rootView = container
            statusView = label
        }
    }

    fun update(statusText: String) {
        if (rootView == null) {
            show(statusText)
            return
        }
        statusView?.text = statusText
    }

    fun hide() {
        val v = rootView ?: return
        runCatching { windowManager.removeView(v) }
        rootView = null
        statusView = null
    }
}
