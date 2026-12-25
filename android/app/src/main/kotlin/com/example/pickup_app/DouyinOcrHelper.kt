package com.example.pickup_app

import android.accessibilityservice.AccessibilityService
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.view.Display
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.TextRecognizer
import com.google.mlkit.vision.text.chinese.ChineseTextRecognizerOptions

/**
 * 端侧离线中文 OCR 辅助器（Android 11+ 无障碍截屏 + Bundled ML Kit Chinese OCR）。
 *
 * 解决抖音商城「我」、订单列表与物流详情页使用 LynxView / FlattenUI 画布渲染、
 * 不向 AccessibilityService 暴露子节点的问题。全程纯本地内存处理、零联网、零磁盘落盘、
 * 不依赖 Google Play 服务，且自动过滤 Parcly 自身悬浮条文案。
 */
object DouyinOcrHelper {

    data class OcrElementBox(
        val text: String,
        val bounds: Rect
    )

    data class OcrLineItem(
        val text: String,
        val bounds: Rect,
        val elements: List<OcrElementBox>
    )

    data class OcrSnapshot(
        val timestampMs: Long,
        val lines: List<String>,
        val lineItems: List<OcrLineItem>,
        val textBoxes: List<Pair<String, Rect>>
    )

    private val WAYBILL_SPACED_PREFIX_REGEX = Regex(
        """(?i)(?<![A-Za-z0-9])(SF|YT|JT|JD(?:VA|VB|VC|V|00)?|DPK)\s*([0-9O\s]{9,19})"""
    )

    private val WAYBILL_SPACED_DIGITS_REGEX = Regex(
        """(?<!\d)(\d{3,5}(?:\s+\d{3,5}){2,3})(?!\d)"""
    )

    private val COPY_DIVIDER_REGEX = Regex("""([A-Za-z0-9])\s*[|｜丨Il]\s*复制""")

    private val WAYBILL_SPURIOUS_TRAILING_ONE_REGEX = Regex(
        """(?i)(?<![A-Za-z0-9])(SF\d{13}|YT\d{13}|JT\d{13}|JD[A-Z0-9]{13}|77\d{13}|(?:73|75|76|78)\d{12}|(?:43|46)\d{11}|(?:43|46)\d{13}|9[78]\d{11})1(?=\s*复制)"""
    )

    private val LEADING_BADGE_REGEX = Regex("^[0-9+\\s]+")

    @Volatile
    private var recognizerInstance: TextRecognizer? = null

    private fun getRecognizer(): TextRecognizer {
        return recognizerInstance ?: synchronized(this) {
            recognizerInstance ?: TextRecognition.getClient(
                ChineseTextRecognizerOptions.Builder().build()
            ).also { recognizerInstance = it }
        }
    }

    /**
     * 通过无障碍截屏（API 30+）执行一次端侧离线 OCR，所有识别框自动缩放至物理屏幕坐标系。
     * callback 参数：(snapshot, errorCode)；errorCode == 0 表示成功或无需重试。
     */
    fun captureAndRecognize(
        service: AccessibilityService,
        targetScreenWidth: Int,
        targetScreenHeight: Int,
        callback: (OcrSnapshot?, Int) -> Unit
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            callback(null, -1)
            return
        }

        val accepted = runCatching {
            service.takeScreenshot(
                Display.DEFAULT_DISPLAY,
                service.mainExecutor,
                object : AccessibilityService.TakeScreenshotCallback {
                    override fun onSuccess(screenshotResult: AccessibilityService.ScreenshotResult) {
                        var swBmp: Bitmap? = null
                        val hwBuffer = screenshotResult.hardwareBuffer
                        try {
                            val hwBmp = Bitmap.wrapHardwareBuffer(hwBuffer, screenshotResult.colorSpace)
                            swBmp = hwBmp?.copy(Bitmap.Config.ARGB_8888, false)
                            hwBmp?.recycle()
                        } catch (_: Throwable) {
                            swBmp?.recycle()
                            swBmp = null
                        } finally {
                            runCatching { hwBuffer.close() }
                        }

                        val bmp = swBmp
                        if (bmp == null || bmp.width <= 0 || bmp.height <= 0) {
                            bmp?.recycle()
                            callback(null, -2)
                            return
                        }

                        val scaleX = if (targetScreenWidth > 0) {
                            targetScreenWidth.toFloat() / bmp.width.toFloat()
                        } else {
                            1f
                        }
                        val scaleY = if (targetScreenHeight > 0) {
                            targetScreenHeight.toFloat() / bmp.height.toFloat()
                        } else {
                            1f
                        }

                        val image = InputImage.fromBitmap(bmp, 0)
                        getRecognizer()
                            .process(image)
                            .addOnSuccessListener { visionText ->
                                val items = ArrayList<OcrLineItem>(64)
                                val rawLines = ArrayList<String>(64)
                                val boxes = ArrayList<Pair<String, Rect>>(64)

                                for (block in visionText.textBlocks) {
                                    for (line in block.lines) {
                                        val txt = line.text.trim()
                                        if (txt.isEmpty()) continue
                                        // 过滤 Parcly 自身悬浮条文案，避免干扰页面判断与点击
                                        if (txt.contains("抖音同步中") || txt.contains("Parcly")) {
                                            continue
                                        }
                                        val lineRect = scaleRect(line.boundingBox, scaleX, scaleY)
                                        if (lineRect.isEmpty) continue

                                        val elems = ArrayList<OcrElementBox>(line.elements.size)
                                        for (el in line.elements) {
                                            val et = el.text.trim()
                                            if (et.isEmpty()) continue
                                            val er = scaleRect(el.boundingBox, scaleX, scaleY)
                                            if (!er.isEmpty) {
                                                elems.add(OcrElementBox(et, er))
                                            }
                                        }

                                        items.add(OcrLineItem(txt, lineRect, elems))
                                        rawLines.add(txt)
                                        if (txt.length in 2..90) {
                                            boxes.add(txt to lineRect)
                                        }
                                    }
                                }

                                val snapshot = OcrSnapshot(
                                    timestampMs = System.currentTimeMillis(),
                                    lines = normalizeLinesForParser(rawLines),
                                    lineItems = items,
                                    textBoxes = boxes
                                )
                                callback(snapshot, 0)
                            }
                            .addOnFailureListener {
                                callback(null, -3)
                            }
                            .addOnCompleteListener {
                                runCatching { bmp.recycle() }
                            }
                    }

                    override fun onFailure(errorCode: Int) {
                        callback(null, errorCode)
                    }
                }
            )
        }
        if (accepted.isFailure) {
            callback(null, -4)
        }
    }

    /** 按优先级在 OCR 结果中定位单个目标文案对应的物理屏幕矩形 */
    fun findBestTarget(
        snapshot: OcrSnapshot,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE
    ): Pair<String, Rect>? {
        for (target in labels) {
            // 1) 优先匹配紧凑的独立行或独立词元素
            for (line in snapshot.lineItems) {
                if (line.bounds.top < minTopY || line.bounds.bottom > maxBottomY) continue
                if (matchesOcrLabel(line.text, target) && line.text.length <= target.length + 6) {
                    return target to line.bounds
                }
                for (el in line.elements) {
                    if (el.bounds.top < minTopY || el.bounds.bottom > maxBottomY) continue
                    if (matchesOcrLabel(el.text, target) && el.text.length <= target.length + 6) {
                        return target to el.bounds
                    }
                }
            }

            // 2) 再在横向合并行中精确切分目标词（如「待支付 待发货 待收货 待评价 售后」）
            for (line in snapshot.lineItems) {
                if (line.bounds.top < minTopY || line.bounds.bottom > maxBottomY) continue
                val rect = locateSubTargetInLine(line, target)
                if (rect != null && !rect.isEmpty) {
                    return target to rect
                }
            }
        }
        return null
    }

    /** 在 OCR 结果中查找所有纵向出现的可点击目标（如订单列表页多张卡片上的「查看物流」） */
    fun findAllTargets(
        snapshot: OcrSnapshot,
        labels: List<String>,
        minTopY: Int = 0,
        maxBottomY: Int = Int.MAX_VALUE
    ): List<Pair<String, Rect>> {
        val out = mutableListOf<Pair<String, Rect>>()
        for (line in snapshot.lineItems) {
            if (line.bounds.top < minTopY || line.bounds.bottom > maxBottomY) continue
            var matchedInLine = false
            for (target in labels) {
                if (matchesOcrLabel(line.text, target) && line.text.length <= target.length + 6) {
                    out.add(target to line.bounds)
                    matchedInLine = true
                    break
                }
            }
            if (matchedInLine) continue

            for (target in labels) {
                if (!line.text.contains(target, ignoreCase = true)) continue
                val rect = locateSubTargetInLine(line, target)
                if (rect != null && !rect.isEmpty) {
                    out.add(target to rect)
                    break
                }
            }
        }
        return out.sortedBy { it.second.top }
    }

    /** 对 OCR 输出行清理「| 复制」竖线干扰并追加去空格/修字符的候选运单号文本 */
    fun normalizeLinesForParser(rawLines: List<String>): List<String> {
        val out = LinkedHashSet<String>(rawLines.size + 8)
        for (line in rawLines) {
            val sanitized = line
                .replace(COPY_DIVIDER_REGEX, "$1 复制")
                .replace(WAYBILL_SPURIOUS_TRAILING_ONE_REGEX, "$1")
            out.add(sanitized)

            WAYBILL_SPACED_PREFIX_REGEX.findAll(sanitized).forEach { m ->
                val prefix = m.groupValues[1].uppercase()
                val body = m.groupValues[2]
                    .replace(" ", "")
                    .replace('O', '0')
                    .replace('o', '0')
                if (body.length in 9..15 && body.all { it.isDigit() }) {
                    out.add("$prefix$body")
                }
            }

            WAYBILL_SPACED_DIGITS_REGEX.findAll(sanitized).forEach { m ->
                val collapsed = m.groupValues[1].replace(" ", "")
                if (collapsed.length in 12..15) {
                    out.add(collapsed)
                }
            }
        }
        return out.toList()
    }

    private fun locateSubTargetInLine(line: OcrLineItem, target: String): Rect? {
        val idx = line.text.indexOf(target, ignoreCase = true)
        if (idx < 0 || line.text.isEmpty()) return null

        // 优先使用元素级最小滑窗并集矩形
        val elems = line.elements
        if (elems.isNotEmpty()) {
            var bestSpan = Int.MAX_VALUE
            var bestRect: Rect? = null
            for (i in elems.indices) {
                val sb = StringBuilder()
                for (j in i until elems.size) {
                    sb.append(elems[j].text)
                    val joined = sb.toString()
                    if (joined.contains(target, ignoreCase = true)) {
                        val span = joined.length
                        if (span < bestSpan) {
                            bestSpan = span
                            val union = Rect(elems[i].bounds)
                            for (k in (i + 1)..j) {
                                union.union(elems[k].bounds)
                            }
                            bestRect = union
                        }
                        break
                    }
                    if (joined.length > target.length + 10) break
                }
            }
            if (bestRect != null) return bestRect
        }

        // 兜底：按字符比例在整行矩形上做水平切片
        val ratioStart = idx.toFloat() / line.text.length.toFloat()
        val ratioEnd = (idx + target.length).toFloat() / line.text.length.toFloat()
        val width = line.bounds.width()
        val subLeft = line.bounds.left + (width * ratioStart).toInt()
        val subRight = (line.bounds.left + (width * ratioEnd).toInt()).coerceAtLeast(subLeft + 24)
        return Rect(subLeft, line.bounds.top, subRight.coerceAtMost(line.bounds.right), line.bounds.bottom)
    }

    private fun matchesOcrLabel(candidate: String, target: String): Boolean {
        val s = candidate.trim().replaceFirst(LEADING_BADGE_REGEX, "")
        if (s.isEmpty()) return false
        if (s.equals(target, ignoreCase = true)) return true
        if (!s.startsWith(target, ignoreCase = true)) return false
        if (s.length > target.length + 6) return false
        val next = s[target.length]
        return next == ' ' ||
            next == '›' ||
            next == '>' ||
            next == '》' ||
            next == '→' ||
            next == '(' ||
            next == '（' ||
            next == '·' ||
            next.isDigit()
    }

    private fun scaleRect(src: Rect?, scaleX: Float, scaleY: Float): Rect {
        if (src == null || src.isEmpty) return Rect()
        val left = (src.left * scaleX).toInt().coerceAtLeast(0)
        val top = (src.top * scaleY).toInt().coerceAtLeast(0)
        val right = (src.right * scaleX).toInt().coerceAtLeast(left + 1)
        val bottom = (src.bottom * scaleY).toInt().coerceAtLeast(top + 1)
        return Rect(left, top, right, bottom)
    }
}
