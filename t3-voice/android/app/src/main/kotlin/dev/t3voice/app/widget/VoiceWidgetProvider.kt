package dev.t3voice.app.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.view.View
import android.widget.RemoteViews
import dev.t3voice.app.R
import dev.t3voice.app.VoiceApplication
import dev.t3voice.app.service.VoiceForegroundService
import dev.t3voice.app.state.ListeningState
import dev.t3voice.app.state.VoiceState
import dev.t3voice.app.trigger.TileLaunchActivity

class VoiceWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        val state = currentState(context)
        for (appWidgetId in appWidgetIds) {
            appWidgetManager.updateAppWidget(appWidgetId, buildViews(context, state))
        }
    }

    companion object {
        fun updateAll(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val component = ComponentName(context, VoiceWidgetProvider::class.java)
            val ids = manager.getAppWidgetIds(component)
            if (ids.isEmpty()) return
            val views = buildViews(context, currentState(context))
            for (id in ids) {
                manager.updateAppWidget(id, views)
            }
        }

        private fun currentState(context: Context): VoiceState =
            (context.applicationContext as? VoiceApplication)?.voiceState?.value ?: VoiceState()

        private fun tailTranscript(raw: String, maxChars: Int = 145): String {
            val clean = raw.trim().replace(Regex("\\s+"), " ")
            if (clean.length <= maxChars) return clean
            val tail = clean.takeLast(maxChars)
            val wordAligned = tail.substringAfter(' ', missingDelimiterValue = tail).trimStart()
            return "… $wordAligned"
        }

        private fun buildViews(context: Context, state: VoiceState): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.widget_voice_toggle)
            when (state.listening) {
                ListeningState.LISTENING -> {
                    views.setInt(R.id.widget_root, "setBackgroundResource", R.drawable.widget_bg_on)
                    views.setInt(R.id.widget_icon, "setColorFilter", Color.parseColor("#38BDF8"))
                    views.setTextColor(R.id.widget_status, Color.parseColor("#BAE6FD"))
                    views.setTextViewText(R.id.widget_badge, "ON")
                    views.setTextColor(R.id.widget_badge, Color.parseColor("#38BDF8"))
                }
                ListeningState.MUTED -> {
                    views.setInt(R.id.widget_root, "setBackgroundResource", R.drawable.widget_bg_muted)
                    views.setInt(R.id.widget_icon, "setColorFilter", Color.parseColor("#F59E0B"))
                    views.setTextColor(R.id.widget_status, Color.parseColor("#FDE68A"))
                    views.setTextViewText(R.id.widget_badge, "ON")
                    views.setTextColor(R.id.widget_badge, Color.parseColor("#F59E0B"))
                }
                ListeningState.STOPPED -> {
                    views.setInt(R.id.widget_root, "setBackgroundResource", R.drawable.widget_bg_off)
                    views.setInt(R.id.widget_icon, "setColorFilter", Color.parseColor("#A1A1AA"))
                    views.setTextColor(R.id.widget_status, Color.parseColor("#94A3B8"))
                    views.setTextViewText(R.id.widget_badge, "OFF")
                    views.setTextColor(R.id.widget_badge, Color.parseColor("#71717A"))
                }
            }
            val status = when {
                state.isSpeaking -> "Reading aloud"
                state.listening == ListeningState.STOPPED -> "Off"
                else -> state.listening.label
            }
            views.setTextViewText(R.id.widget_status, status)
            val transcript = tailTranscript(state.transcriptBuffer)
            views.setViewVisibility(R.id.widget_transcript, if (transcript.isEmpty()) View.GONE else View.VISIBLE)
            views.setTextViewText(R.id.widget_transcript, transcript)

            val pendingIntent = if (state.listening == ListeningState.STOPPED) {
                val launch = Intent(context, TileLaunchActivity::class.java)
                    .setAction(VoiceForegroundService.ACTION_LISTEN)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                PendingIntent.getActivity(
                    context,
                    101,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            } else {
                val stop = VoiceForegroundService.intent(context, VoiceForegroundService.ACTION_STOP)
                PendingIntent.getService(
                    context,
                    102,
                    stop,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            }
            views.setOnClickPendingIntent(R.id.widget_root, pendingIntent)
            return views
        }
    }
}
