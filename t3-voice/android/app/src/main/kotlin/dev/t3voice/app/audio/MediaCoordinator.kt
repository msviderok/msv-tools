package dev.t3voice.app.audio

import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.session.MediaController
import android.media.session.MediaSession
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.service.notification.NotificationListenerService

class MediaNotificationListenerService : NotificationListenerService()

internal val speechAttributes: AudioAttributes
    get() = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANT)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()

class MediaCoordinator(private val context: Context, onFocusLost: () -> Unit) {
    private val audio = context.getSystemService(AudioManager::class.java)
    private val sessions = context.getSystemService(MediaSessionManager::class.java)
    private val notificationManager = context.getSystemService(NotificationManager::class.java)
    private val listener = ComponentName(context, MediaNotificationListenerService::class.java)
    private val paused = mutableMapOf<MediaSession.Token, MediaController>()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
        .setAudioAttributes(speechAttributes)
        .setOnAudioFocusChangeListener {
            if (it == AudioManager.AUDIOFOCUS_LOSS || it == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) onFocusLost()
        }
        .build()
    private var focusHeld = false
    private var dictation = false
    private var readAloud = false

    fun setDictation(active: Boolean) {
        if (dictation == active) return
        dictation = active
        updateSessions()
    }

    fun setReadAloud(active: Boolean) {
        if (readAloud == active) return
        readAloud = active
        if (active) {
            // Identify playing sessions before the focus request asks them to pause.
            updateSessions()
            focusHeld = audio.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        } else {
            if (focusHeld) audio.abandonAudioFocusRequest(focus)
            focusHeld = false
            updateSessions()
        }
    }

    private fun updateSessions() {
        if (dictation || readAloud) {
            if (!notificationManager.isNotificationListenerAccessGranted(listener)) return
            val active = runCatching { sessions.getActiveSessions(listener) }.getOrDefault(emptyList())
            for (controller in active) {
                val state = controller.playbackState ?: continue
                if (state.state == PlaybackState.STATE_PLAYING &&
                    state.actions and PlaybackState.ACTION_PAUSE != 0L &&
                    state.actions and PlaybackState.ACTION_PLAY != 0L
                ) {
                    if (runCatching { controller.transportControls.pause() }.isSuccess) {
                        paused[controller.sessionToken] = controller
                    }
                }
            }
        } else {
            val stillActive = runCatching { sessions.getActiveSessions(listener) }.getOrDefault(emptyList())
            for (controller in stillActive.filter { it.sessionToken in paused }) {
                if (controller.playbackState?.state == PlaybackState.STATE_PAUSED) {
                    runCatching { controller.transportControls.play() }
                }
            }
            paused.clear()
        }
    }

    fun close() {
        setDictation(false)
        setReadAloud(false)
    }
}
