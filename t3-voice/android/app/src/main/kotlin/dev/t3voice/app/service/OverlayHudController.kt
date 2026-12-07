package dev.t3voice.app.service

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import dev.t3voice.app.state.ListeningState
import dev.t3voice.app.state.VoiceSettings
import dev.t3voice.app.state.VoiceState
import kotlin.math.abs
import kotlin.math.roundToInt

class OverlayHudController(
    private val context: Context,
    private val onMoved: (Int, Int) -> Unit,
) {
    private val windows = context.getSystemService(WindowManager::class.java)
    private var root: LinearLayout? = null
    private lateinit var header: TextView
    private lateinit var transcript: TextView
    private lateinit var meter: ProgressBar
    private lateinit var params: WindowManager.LayoutParams
    private var dragging = false
    private var savedPosition: Pair<Int, Int>? = null

    fun render(state: VoiceState, settings: VoiceSettings) {
        if (!settings.showTeleprompterHud || state.listening == ListeningState.STOPPED ||
            !Settings.canDrawOverlays(context)
        ) {
            close()
            return
        }
        val position = settings.hudOffsetX to settings.hudOffsetY
        if (root == null) create(position)
        val layout = root ?: return
        if (!dragging && position != savedPosition) {
            savedPosition = position
            move(layout, position.first, position.second)
        }
        val color = when (state.listening) {
            ListeningState.LISTENING -> Color.rgb(143, 232, 190)
            ListeningState.MUTED -> Color.rgb(255, 207, 129)
            ListeningState.STOPPED -> Color.LTGRAY
        }
        header.text = if (state.isSpeaking) "●  Reading aloud" else "●  ${state.listening.label}"
        header.setTextColor(color)
        meter.progressTintList = ColorStateList.valueOf(color)
        meter.progress = (state.inputLevel.coerceIn(0f, 1f) * 100).roundToInt()
        transcript.text = state.transcriptBuffer.takeLast(400)
        transcript.visibility = if (state.transcriptBuffer.isBlank()) View.GONE else View.VISIBLE
    }

    private fun create(position: Pair<Int, Int>) {
        val width = minOf(dp(280), windows.currentWindowMetrics.bounds.width() - dp(24)).coerceAtLeast(dp(120))
        params = WindowManager.LayoutParams(
            width, WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = position.first
            y = position.second
        }
        val layout = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = GradientDrawable().apply {
                cornerRadius = dp(18).toFloat()
                setColor(Color.rgb(23, 36, 33))
                setStroke(dp(1), Color.rgb(69, 92, 84))
            }
            setPadding(dp(14), 0, dp(14), dp(8))
            elevation = dp(5).toFloat()
        }
        header = TextView(context).apply {
            textSize = 14f
            gravity = Gravity.CENTER_VERTICAL
            minHeight = dp(42)
        }
        meter = ProgressBar(context, null, android.R.attr.progressBarStyleHorizontal).apply { max = 100 }
        transcript = TextView(context).apply {
            setTextColor(Color.WHITE)
            textSize = 15f
            maxLines = 4
            ellipsize = android.text.TextUtils.TruncateAt.END
            setPadding(0, dp(6), 0, 0)
        }
        layout.addView(header)
        layout.addView(meter, LinearLayout.LayoutParams(-1, dp(5)))
        layout.addView(transcript)
        installDrag(layout)
        if (runCatching { windows.addView(layout, params) }.isSuccess) {
            root = layout
            savedPosition = position
            move(layout, position.first, position.second)
        }
    }

    @SuppressLint("ClickableViewAccessibility") // Drag-only header. The HUD can be reset in Settings.
    private fun installDrag(layout: View) {
        var initialX = 0
        var initialY = 0
        var touchX = 0f
        var touchY = 0f
        val slop = ViewConfiguration.get(context).scaledTouchSlop
        header.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    initialX = params.x
                    initialY = params.y
                    touchX = event.rawX
                    touchY = event.rawY
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - touchX
                    val dy = event.rawY - touchY
                    if (dragging || abs(dx) > slop || abs(dy) > slop) {
                        dragging = true
                        move(layout, initialX + dx.roundToInt(), initialY + dy.roundToInt())
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragging) {
                        onMoved(params.x, params.y)
                    }
                    dragging = false
                    true
                }
                else -> false
            }
        }
    }

    private fun move(view: View, x: Int, y: Int) {
        val bounds = windows.currentWindowMetrics.bounds
        params.x = x.coerceIn(0, (bounds.width() - params.width).coerceAtLeast(0))
        params.y = y.coerceIn(0, (bounds.height() - maxOf(view.height, dp(60)) - dp(54)).coerceAtLeast(0))
        runCatching { windows.updateViewLayout(view, params) }
    }

    fun close() {
        root?.let { runCatching { windows.removeViewImmediate(it) } }
        root = null
        dragging = false
        savedPosition = null
    }

    private fun dp(value: Int) = (value * context.resources.displayMetrics.density).roundToInt()
}
