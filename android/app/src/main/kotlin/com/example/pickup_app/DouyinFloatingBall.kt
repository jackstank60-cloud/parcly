package com.example.pickup_app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.TextView
import kotlin.math.abs

/**
 * 抖音 / 抖音商城右侧边缘轻量悬浮采集按钮「抓」（可选开关，默认关闭）。
 * 仅在抖音系 App 前台且用户主动开启开关与悬浮窗权限时展示，离开后立即隐藏。
 */
class DouyinFloatingBall(
    private val context: Context,
    private val onCaptureClick: () -> Unit
) {
    private val windowManager =
        context.applicationContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop

    private var ballView: TextView? = null
    private var currentY: Int = -1

    @SuppressLint("ClickableViewAccessibility")
    fun show() {
        mainHandler.post {
            if (ballView != null) return@post
            if (!Settings.canDrawOverlays(context)) return@post

            val dm = context.resources.displayMetrics
            if (currentY < 0) {
                currentY = (dm.heightPixels * 0.44f).toInt()
            }

            val sizePx = dp(46)
            val view = TextView(context).apply {
                text = "抓"
                setTextColor(Color.WHITE)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(Typeface.DEFAULT_BOLD)
                gravity = Gravity.CENTER
                elevation = dp(6).toFloat()
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(Color.parseColor("#E6161823")) // 抖音黑半透明
                    setStroke(dp(1), Color.parseColor("#B3FFFFFF"))
                }
            }

            val overlayType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            }

            val params = WindowManager.LayoutParams(
                sizePx,
                sizePx,
                overlayType,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT
            ).apply {
                gravity = Gravity.TOP or Gravity.END
                x = dp(10)
                y = currentY
            }

            var downRawY = 0f
            var startParamY = 0
            var moved = false

            view.setOnTouchListener { v, event ->
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downRawY = event.rawY
                        startParamY = params.y
                        moved = false
                        v.alpha = 0.8f
                        true
                    }

                    MotionEvent.ACTION_MOVE -> {
                        val dy = (event.rawY - downRawY).toInt()
                        if (abs(dy) > touchSlop) {
                            moved = true
                            val maxY = (dm.heightPixels - sizePx - dp(40)).coerceAtLeast(dp(80))
                            params.y = (startParamY + dy).coerceIn(dp(80), maxY)
                            currentY = params.y
                            runCatching { windowManager.updateViewLayout(v, params) }
                        }
                        true
                    }

                    MotionEvent.ACTION_UP -> {
                        v.alpha = 1f
                        if (!moved) {
                            onCaptureClick()
                        }
                        true
                    }

                    MotionEvent.ACTION_CANCEL -> {
                        v.alpha = 1f
                        true
                    }

                    else -> false
                }
            }

            runCatching {
                windowManager.addView(view, params)
                ballView = view
            }
        }
    }

    fun hide() {
        mainHandler.post {
            ballView?.let { view ->
                runCatching { windowManager.removeView(view) }
            }
            ballView = null
        }
    }

    private fun dp(value: Int): Int = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        value.toFloat(),
        context.resources.displayMetrics
    ).toInt()
}
