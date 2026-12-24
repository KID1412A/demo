package com.local.agenttaskobserver

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.util.TypedValue
import android.view.View

data class OverlayTaskSummary(
    val connected: Boolean = false,
    val running: Int = 0,
    val waiting: Int = 0,
    val done: Int = 0,
    val failed: Int = 0,
    val isStale: Boolean = false,
    val lastSuccessAtMs: Long = 0L
)

/**
 * Cute cartoon metallic chibi robot mascot whose head antenna projects a luminous
 * holographic task-status board above it, with natural short arms at its sides.
 */
class FloatingMascotView(context: Context) : View(context) {
    private var summary = OverlayTaskSummary()

    private val density = resources.displayMetrics.density
    private fun dp(v: Float): Float = v * density
    private fun sp(v: Float): Float =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, v, resources.displayMetrics)

    private val boardRect = RectF()
    private val boardGlossRect = RectF()
    private val headRect = RectF()
    private val headRimRect = RectF()
    private val visorRect = RectF()
    private val bodyRect = RectF()
    private val chestRect = RectF()
    private val earLeftRect = RectF()
    private val earRightRect = RectF()
    private val armLeftRect = RectF()
    private val armRightRect = RectF()
    private val footLeftRect = RectF()
    private val footRightRect = RectF()
    private val eyeRect = RectF()
    private val smileRect = RectF()
    private val beamPath = Path()
    private val bracketPath = Path()

    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }

    private val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(85, 2, 8, 23)
    }

    private val beamPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    private val boardBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    private val boardStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = dp(1.3f)
    }

    private val bracketPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = dp(1.8f)
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }

    private val countPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#F8FAFC")
        textSize = sp(11.5f)
        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
    }

    private val offlinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#CBD5E1")
        textSize = sp(10.5f)
        typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        textAlign = Paint.Align.CENTER
    }

    private val shellPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    private val shellOutlinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = dp(1.35f)
        color = Color.parseColor("#1E3557")
    }

    init {
        isClickable = true
        isLongClickable = true
        updateContentDescription()
    }

    fun updateSummary(next: OverlayTaskSummary) {
        if (summary == next) return
        summary = next
        updateContentDescription()
        requestLayout()
        invalidate()
    }

    private fun updateContentDescription() {
        contentDescription = if (!summary.connected) {
            "AgentTaskObserver 悬浮窗，未连接，点击打开应用，长按隐藏"
        } else {
            val failPart = if (summary.failed > 0) "，失败 ${summary.failed}" else ""
            val stalePart = if (summary.isStale && summary.lastSuccessAtMs > 0L) {
                "，旧数据，最后同步 ${FloatingSchedule.formatMinute(FloatingSchedule.currentMinuteOfDay(summary.lastSuccessAtMs))}"
            } else {
                ""
            }
            "AgentTaskObserver 悬浮窗，运行 ${summary.running}，等待 ${summary.waiting}，完成 ${summary.done}$failPart$stalePart，点击打开应用，长按隐藏"
        }
    }

    private fun statusEntries(): List<Pair<Int, String>> {
        if (!summary.connected) return emptyList()
        val list = mutableListOf(
            Color.parseColor("#38DB7B") to summary.running.toString(),
            Color.parseColor("#FACC15") to summary.waiting.toString(),
            Color.parseColor("#94A3B8") to summary.done.toString()
        )
        if (summary.failed > 0) {
            list.add(Color.parseColor("#F87171") to summary.failed.toString())
        }
        if (summary.isStale && summary.lastSuccessAtMs > 0L) {
            val time = FloatingSchedule.formatMinute(FloatingSchedule.currentMinuteOfDay(summary.lastSuccessAtMs))
            list.add(Color.parseColor("#FBBF24") to "旧$time")
        }
        return list
    }

    private fun desiredBoardWidth(): Float {
        if (!summary.connected) return dp(76f)
        val entries = statusEntries()
        val padH = dp(10f)
        val itemGap = dp(7.5f)
        val dotDiameter = dp(6.8f)
        val dotTextGap = dp(3.5f)
        var total = padH * 2f
        entries.forEachIndexed { idx, (_, txt) ->
            if (idx > 0) total += itemGap
            total += dotDiameter + dotTextGap + countPaint.measureText(txt)
        }
        return maxOf(dp(90f), total)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val boardW = desiredBoardWidth()
        val w = maxOf(dp(94f), boardW + dp(10f)).toInt()
        val h = dp(106f).toInt()
        setMeasuredDimension(w, h)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val cx = w / 2f

        val hasWaiting = summary.connected && summary.waiting > 0
        val hasFailed = summary.connected && summary.failed > 0
        val isRunning = summary.connected && summary.running > 0
        val accentColor = when {
            hasWaiting -> Color.parseColor("#FACC15")
            hasFailed -> Color.parseColor("#F87171")
            isRunning -> Color.parseColor("#38E8C6")
            summary.connected -> Color.parseColor("#4BE8FF")
            else -> Color.parseColor("#7A8CA5")
        }
        val aR = Color.red(accentColor)
        val aG = Color.green(accentColor)
        val aB = Color.blue(accentColor)

        // Layout coordinates (top -> bottom):
        // 1) Holographic projected task board
        val boardW = desiredBoardWidth().coerceAtMost(w - dp(6f))
        val boardH = dp(26f)
        val boardLeft = cx - boardW / 2f
        val boardTop = dp(3f)
        boardRect.set(boardLeft, boardTop, boardLeft + boardW, boardTop + boardH)
        val boardRadius = dp(8f)

        // 2) Antenna emitter orb sitting above the steel head
        val headW = dp(42f)
        val headH = dp(30f)
        val antOrbY = boardRect.bottom + dp(14.5f)
        val headTop = antOrbY + dp(7.0f)
        headRect.set(cx - headW / 2f, headTop, cx + headW / 2f, headTop + headH)

        val bodyW = dp(26f)
        val bodyH = dp(15.5f)
        val bodyTop = headRect.bottom - dp(2.2f)
        bodyRect.set(cx - bodyW / 2f, bodyTop, cx + bodyW / 2f, bodyTop + bodyH)

        // --- A. Holographic projection light cone from antenna orb up to task board ---
        beamPath.reset()
        beamPath.moveTo(cx - dp(2.2f), antOrbY - dp(1f))
        beamPath.lineTo(boardRect.left + dp(7f), boardRect.bottom - dp(1f))
        beamPath.lineTo(boardRect.right - dp(7f), boardRect.bottom - dp(1f))
        beamPath.lineTo(cx + dp(2.2f), antOrbY - dp(1f))
        beamPath.close()

        beamPaint.shader = LinearGradient(
            0f, antOrbY, 0f, boardRect.bottom,
            Color.argb(145, aR, aG, aB),
            Color.argb(26, aR, aG, aB),
            Shader.TileMode.CLAMP
        )
        canvas.drawPath(beamPath, beamPaint)

        // Thin bright projection edge rays for crisp sci-fi hologram feel
        strokePaint.color = Color.argb(120, aR, aG, aB)
        strokePaint.strokeWidth = dp(0.9f)
        canvas.drawLine(cx - dp(1.8f), antOrbY - dp(1.5f), boardRect.left + dp(8f), boardRect.bottom, strokePaint)
        canvas.drawLine(cx + dp(1.8f), antOrbY - dp(1.5f), boardRect.right - dp(8f), boardRect.bottom, strokePaint)

        // Subtle horizontal holographic scan ring mid-beam
        val midBeamY = (antOrbY + boardRect.bottom) * 0.52f
        val midHalfW = (boardW * 0.28f).coerceAtLeast(dp(12f))
        strokePaint.color = Color.argb(80, aR, aG, aB)
        strokePaint.strokeWidth = dp(0.8f)
        canvas.drawLine(cx - midHalfW, midBeamY, cx + midHalfW, midBeamY, strokePaint)

        // --- B. Projected holographic task board ---
        // Soft outer glow behind hologram board
        fillPaint.shader = null
        fillPaint.color = Color.argb(38, aR, aG, aB)
        canvas.drawRoundRect(
            boardRect.left - dp(1.5f), boardRect.top - dp(1.5f),
            boardRect.right + dp(1.5f), boardRect.bottom + dp(1.5f),
            boardRadius + dp(1.5f), boardRadius + dp(1.5f), fillPaint
        )

        val topBg = when {
            hasWaiting -> Color.argb(236, 56, 39, 8)
            hasFailed -> Color.argb(236, 58, 18, 22)
            else -> Color.argb(236, 11, 29, 58)
        }
        val botBg = when {
            hasWaiting -> Color.argb(242, 31, 21, 5)
            hasFailed -> Color.argb(242, 32, 9, 12)
            else -> Color.argb(242, 7, 17, 36)
        }
        boardBgPaint.shader = LinearGradient(
            0f, boardRect.top, 0f, boardRect.bottom,
            topBg, botBg, Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(boardRect, boardRadius, boardRadius, boardBgPaint)

        // Faint hologram top sheen
        boardGlossRect.set(
            boardRect.left + dp(2f), boardRect.top + dp(1.5f),
            boardRect.right - dp(2f), boardRect.top + boardH * 0.42f
        )
        fillPaint.color = Color.argb(26, aR, aG, aB)
        canvas.drawRoundRect(boardGlossRect, dp(6f), dp(6f), fillPaint)

        // Translucent hologram border + bright HUD corner brackets
        boardStrokePaint.color = Color.argb(175, aR, aG, aB)
        canvas.drawRoundRect(boardRect, boardRadius, boardRadius, boardStrokePaint)

        val brLen = dp(5.5f)
        bracketPaint.color = accentColor
        // Top-left & bottom-right subtle HUD corner accents
        bracketPath.reset()
        bracketPath.moveTo(boardRect.left + dp(1.2f), boardRect.top + brLen)
        bracketPath.lineTo(boardRect.left + dp(1.2f), boardRect.top + dp(3.5f))
        bracketPath.quadTo(boardRect.left + dp(1.2f), boardRect.top + dp(1.2f), boardRect.left + dp(3.5f), boardRect.top + dp(1.2f))
        bracketPath.lineTo(boardRect.left + brLen, boardRect.top + dp(1.2f))
        canvas.drawPath(bracketPath, bracketPaint)

        bracketPath.reset()
        bracketPath.moveTo(boardRect.right - brLen, boardRect.top + dp(1.2f))
        bracketPath.lineTo(boardRect.right - dp(3.5f), boardRect.top + dp(1.2f))
        bracketPath.quadTo(boardRect.right - dp(1.2f), boardRect.top + dp(1.2f), boardRect.right - dp(1.2f), boardRect.top + dp(3.5f))
        bracketPath.lineTo(boardRect.right - dp(1.2f), boardRect.top + brLen)
        canvas.drawPath(bracketPath, bracketPaint)

        // Status counts inside projected board
        val centerY = boardRect.centerY()
        if (!summary.connected) {
            val fm = offlinePaint.fontMetrics
            val baseline = centerY - (fm.ascent + fm.descent) / 2f
            canvas.drawText("未连接", cx, baseline, offlinePaint)
        } else {
            val entries = statusEntries()
            val dotRadius = dp(3.3f)
            val dotTextGap = dp(3.5f)
            val itemGap = dp(7.5f)
            var contentWidth = 0f
            entries.forEachIndexed { idx, (_, txt) ->
                if (idx > 0) contentWidth += itemGap
                contentWidth += dotRadius * 2f + dotTextGap + countPaint.measureText(txt)
            }
            var x = cx - contentWidth / 2f
            val fm = countPaint.fontMetrics
            val baseline = centerY - (fm.ascent + fm.descent) / 2f
            entries.forEachIndexed { idx, (color, txt) ->
                if (idx > 0) x += itemGap
                fillPaint.color = Color.argb(72, Color.red(color), Color.green(color), Color.blue(color))
                canvas.drawCircle(x + dotRadius, centerY, dotRadius + dp(1.3f), fillPaint)
                fillPaint.color = color
                canvas.drawCircle(x + dotRadius, centerY, dotRadius, fillPaint)
                x += dotRadius * 2f + dotTextGap
                canvas.drawText(txt, x, baseline, countPaint)
                x += countPaint.measureText(txt)
            }
        }

        // --- C. Redesigned cute metallic chibi robot ---

        // Soft hover shadow below feet
        canvas.drawOval(cx - dp(15f), bodyRect.bottom + dp(3.5f), cx + dp(15f), bodyRect.bottom + dp(8.5f), shadowPaint)

        // Cute short stubby arms tucked naturally at sides (left resting, right tiny friendly tilt)
        val armW = dp(6.2f)
        val armH = dp(11.5f)
        val armTop = bodyRect.top + dp(2.8f)

        // Left short arm
        canvas.save()
        canvas.rotate(14f, bodyRect.left, armTop + dp(2f))
        armLeftRect.set(bodyRect.left - armW + dp(1.5f), armTop, bodyRect.left + dp(1.5f), armTop + armH)
        shellPaint.shader = LinearGradient(
            armLeftRect.left, armLeftRect.top, armLeftRect.right, armLeftRect.bottom,
            Color.parseColor("#E6EFFA"), Color.parseColor("#9EB5D1"), Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(armLeftRect, dp(3.2f), dp(3.2f), shellPaint)
        canvas.drawRoundRect(armLeftRect, dp(3.2f), dp(3.2f), shellOutlinePaint)
        canvas.restore()

        // Right short arm (slight cute wave/tilt)
        canvas.save()
        canvas.rotate(-18f, bodyRect.right, armTop + dp(2f))
        armRightRect.set(bodyRect.right - dp(1.5f), armTop, bodyRect.right + armW - dp(1.5f), armTop + armH)
        shellPaint.shader = LinearGradient(
            armRightRect.left, armRightRect.top, armRightRect.right, armRightRect.bottom,
            Color.parseColor("#E6EFFA"), Color.parseColor("#9EB5D1"), Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(armRightRect, dp(3.2f), dp(3.2f), shellPaint)
        canvas.drawRoundRect(armRightRect, dp(3.2f), dp(3.2f), shellOutlinePaint)
        canvas.restore()

        // Cute rounded steel boots
        val footY = bodyRect.bottom - dp(2.2f)
        footLeftRect.set(cx - dp(9.5f), footY, cx - dp(2.0f), footY + dp(6.0f))
        footRightRect.set(cx + dp(2.0f), footY, cx + dp(9.5f), footY + dp(6.0f))
        fillPaint.shader = null
        fillPaint.color = Color.parseColor("#243E6B")
        canvas.drawRoundRect(footLeftRect, dp(3.2f), dp(3.2f), fillPaint)
        canvas.drawRoundRect(footRightRect, dp(3.2f), dp(3.2f), fillPaint)
        canvas.drawRoundRect(footLeftRect, dp(3.2f), dp(3.2f), shellOutlinePaint)
        canvas.drawRoundRect(footRightRect, dp(3.2f), dp(3.2f), shellOutlinePaint)

        // Compact chubby metallic torso
        shellPaint.shader = LinearGradient(
            bodyRect.left, bodyRect.top, bodyRect.right, bodyRect.bottom,
            Color.parseColor("#EEF5FC"), Color.parseColor("#A5BCD6"), Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(bodyRect, dp(8.5f), dp(8.5f), shellPaint)
        canvas.drawRoundRect(bodyRect, dp(8.5f), dp(8.5f), shellOutlinePaint)

        // Chest emblem + glowing energy core
        chestRect.set(cx - dp(7.5f), bodyRect.top + dp(4.5f), cx + dp(7.5f), bodyRect.bottom - dp(3.2f))
        fillPaint.color = Color.parseColor("#0E2242")
        canvas.drawRoundRect(chestRect, dp(4.5f), dp(4.5f), fillPaint)
        fillPaint.color = Color.argb(90, aR, aG, aB)
        canvas.drawCircle(cx, chestRect.centerY(), dp(3.6f), fillPaint)
        fillPaint.color = accentColor
        canvas.drawCircle(cx, chestRect.centerY(), dp(2.2f), fillPaint)

        // Steel antenna mount & stem on top of head
        fillPaint.color = Color.parseColor("#4A6587")
        canvas.drawRoundRect(cx - dp(5f), headRect.top - dp(2.2f), cx + dp(5f), headRect.top + dp(2f), dp(2f), dp(2f), fillPaint)
        strokePaint.color = Color.parseColor("#2A466F")
        strokePaint.strokeWidth = dp(2.6f)
        canvas.drawLine(cx, headRect.top - dp(1.5f), cx, antOrbY + dp(2f), strokePaint)
        // Metallic sheen on antenna stem
        strokePaint.color = Color.parseColor("#CBD9EA")
        strokePaint.strokeWidth = dp(1.0f)
        canvas.drawLine(cx - dp(0.5f), headRect.top - dp(1.8f), cx - dp(0.5f), antOrbY + dp(2.2f), strokePaint)

        // Glowing hologram emitter orb on antenna tip
        fillPaint.shader = RadialGradient(
            cx, antOrbY, dp(7.5f),
            Color.argb(175, aR, aG, aB),
            Color.TRANSPARENT,
            Shader.TileMode.CLAMP
        )
        canvas.drawCircle(cx, antOrbY, dp(7.5f), fillPaint)
        fillPaint.shader = null
        fillPaint.color = accentColor
        canvas.drawCircle(cx, antOrbY, dp(3.4f), fillPaint)
        fillPaint.color = Color.argb(230, 255, 255, 255)
        canvas.drawCircle(cx - dp(1.0f), antOrbY - dp(1.0f), dp(1.2f), fillPaint)

        // Cute side headphone ear capsules (metallic steel-blue)
        val earW = dp(5.5f)
        val earH = dp(12.5f)
        earLeftRect.set(
            headRect.left - dp(3.2f), headRect.centerY() - earH / 2f,
            headRect.left + earW - dp(3.2f), headRect.centerY() + earH / 2f
        )
        earRightRect.set(
            headRect.right - earW + dp(3.2f), headRect.centerY() - earH / 2f,
            headRect.right + dp(3.2f), headRect.centerY() + earH / 2f
        )
        shellPaint.shader = LinearGradient(
            0f, earLeftRect.top, 0f, earLeftRect.bottom,
            Color.parseColor("#3B8AF0"), Color.parseColor("#184B99"), Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(earLeftRect, dp(3f), dp(3f), shellPaint)
        canvas.drawRoundRect(earRightRect, dp(3f), dp(3f), shellPaint)
        canvas.drawRoundRect(earLeftRect, dp(3f), dp(3f), shellOutlinePaint)
        canvas.drawRoundRect(earRightRect, dp(3f), dp(3f), shellOutlinePaint)

        // Sleek brushed-steel chibi head (cool silver-pearl metallic gradient)
        val headR = dp(13.5f)
        shellPaint.shader = LinearGradient(
            headRect.left, headRect.top, headRect.right, headRect.bottom,
            intArrayOf(
                Color.parseColor("#FFFFFF"),
                Color.parseColor("#D8E6F5"),
                Color.parseColor("#9EB5CE")
            ),
            floatArrayOf(0f, 0.52f, 1f),
            Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(headRect, headR, headR, shellPaint)
        canvas.drawRoundRect(headRect, headR, headR, shellOutlinePaint)

        // Specular steel highlight across top forehead
        headRimRect.set(
            headRect.left + dp(7.5f), headRect.top + dp(1.8f),
            headRect.right - dp(7.5f), headRect.top + dp(5.2f)
        )
        fillPaint.color = Color.argb(190, 255, 255, 255)
        canvas.drawRoundRect(headRimRect, dp(2.5f), dp(2.5f), fillPaint)

        // Curved dark glossy face visor
        visorRect.set(
            headRect.left + dp(5.0f),
            headRect.top + dp(6.2f),
            headRect.right - dp(5.0f),
            headRect.bottom - dp(4.8f)
        )
        shellPaint.shader = LinearGradient(
            0f, visorRect.top, 0f, visorRect.bottom,
            Color.parseColor("#0D2142"), Color.parseColor("#061022"), Shader.TileMode.CLAMP
        )
        canvas.drawRoundRect(visorRect, dp(9.0f), dp(9.0f), shellPaint)
        strokePaint.color = Color.parseColor("#2E5E9E")
        strokePaint.strokeWidth = dp(1.0f)
        canvas.drawRoundRect(visorRect, dp(9.0f), dp(9.0f), strokePaint)

        // Subtle rosy cheek blushes inside visor
        val cheekY = visorRect.bottom - dp(4.8f)
        fillPaint.color = if (hasWaiting) Color.argb(90, 250, 204, 21) else Color.argb(85, 255, 130, 175)
        canvas.drawOval(visorRect.left + dp(3.0f), cheekY - dp(1.6f), visorRect.left + dp(8.2f), cheekY + dp(1.6f), fillPaint)
        canvas.drawOval(visorRect.right - dp(8.2f), cheekY - dp(1.6f), visorRect.right - dp(3.0f), cheekY + dp(1.6f), fillPaint)

        // Expressive cartoon eyes & mouth
        val eyeY = visorRect.centerY() - dp(1.2f)
        val eyeOffsetX = dp(7.2f)
        val eyeColor = when {
            hasWaiting -> Color.parseColor("#FDE047")
            hasFailed -> Color.parseColor("#FCA5A5")
            summary.connected -> Color.parseColor("#5CF2FF")
            else -> Color.parseColor("#7A8CA5")
        }

        if (!summary.connected) {
            // Sleepy offline eyes
            strokePaint.color = eyeColor
            strokePaint.strokeWidth = dp(2.1f)
            canvas.drawLine(cx - eyeOffsetX - dp(3.0f), eyeY, cx - eyeOffsetX + dp(3.0f), eyeY, strokePaint)
            canvas.drawLine(cx + eyeOffsetX - dp(3.0f), eyeY, cx + eyeOffsetX + dp(3.0f), eyeY, strokePaint)
        } else if (!hasWaiting && !hasFailed && !isRunning) {
            // Happy "^ ^" smiling eyes when idle/all done
            strokePaint.color = eyeColor
            strokePaint.strokeWidth = dp(2.3f)
            eyeRect.set(cx - eyeOffsetX - dp(3.3f), eyeY - dp(2.4f), cx - eyeOffsetX + dp(3.3f), eyeY + dp(3.0f))
            canvas.drawArc(eyeRect, 200f, 140f, false, strokePaint)
            eyeRect.set(cx + eyeOffsetX - dp(3.3f), eyeY - dp(2.4f), cx + eyeOffsetX + dp(3.3f), eyeY + dp(3.0f))
            canvas.drawArc(eyeRect, 200f, 140f, false, strokePaint)
        } else {
            // Big sparkly oval cartoon eyes
            val eyeHalfW = dp(3.1f)
            val eyeHalfH = dp(4.3f)
            for (ex in floatArrayOf(cx - eyeOffsetX, cx + eyeOffsetX)) {
                fillPaint.color = Color.argb(65, Color.red(eyeColor), Color.green(eyeColor), Color.blue(eyeColor))
                eyeRect.set(
                    ex - eyeHalfW - dp(1.2f), eyeY - eyeHalfH - dp(1.2f),
                    ex + eyeHalfW + dp(1.2f), eyeY + eyeHalfH + dp(1.2f)
                )
                canvas.drawOval(eyeRect, fillPaint)

                fillPaint.color = eyeColor
                eyeRect.set(ex - eyeHalfW, eyeY - eyeHalfH, ex + eyeHalfW, eyeY + eyeHalfH)
                canvas.drawOval(eyeRect, fillPaint)

                fillPaint.color = Color.WHITE
                canvas.drawCircle(ex - dp(0.9f), eyeY - dp(1.6f), dp(1.3f), fillPaint)
                canvas.drawCircle(ex + dp(1.0f), eyeY + dp(1.3f), dp(0.6f), fillPaint)
            }
        }

        // Cute tiny mouth
        val mouthY = visorRect.bottom - dp(4.6f)
        if (hasWaiting) {
            strokePaint.color = eyeColor
            strokePaint.strokeWidth = dp(1.4f)
            canvas.drawCircle(cx, mouthY, dp(1.8f), strokePaint)
        } else if (summary.connected) {
            strokePaint.color = eyeColor
            strokePaint.strokeWidth = dp(1.5f)
            smileRect.set(cx - dp(3.0f), mouthY - dp(2.0f), cx + dp(3.0f), mouthY + dp(1.7f))
            canvas.drawArc(smileRect, 20f, 140f, false, strokePaint)
        }
    }
}
