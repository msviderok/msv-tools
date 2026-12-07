package dev.t3voice.app.trigger

import android.accessibilityservice.AccessibilityService
import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent
import dev.t3voice.app.MainActivity
import dev.t3voice.app.VoiceApplication
import dev.t3voice.app.service.VoiceForegroundService
import dev.t3voice.app.state.ListeningState

private val Context.listening get() = (applicationContext as VoiceApplication).voiceState.value.listening

class VoiceTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        val tile = qsTile ?: return
        val mode = listening
        tile.state = if (mode == ListeningState.STOPPED) Tile.STATE_INACTIVE else Tile.STATE_ACTIVE
        tile.subtitle = mode.label
        tile.updateTile()
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) unlockAndRun(::toggle) else toggle()
    }

    private fun toggle() {
        if (listening != ListeningState.STOPPED) {
            val result = runCatching {
                startService(VoiceForegroundService.intent(this, VoiceForegroundService.ACTION_MUTE))
            }
            if (result.isSuccess) return
        }
        val launch = Intent(this, TileLaunchActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, launch, PendingIntent.FLAG_IMMUTABLE))
        } else collapseLegacy(launch)
    }

    // Android 12–13 only expose the Intent overload. Android 14 and newer take a PendingIntent.
    @Suppress("DEPRECATION")
    @SuppressLint("StartActivityAndCollapseDeprecated")
    private fun collapseLegacy(launch: Intent) {
        startActivityAndCollapse(launch)
    }
}

@SuppressLint("CustomSplashScreen") // Visible activity for microphone permission, with no splash UI.
class TileLaunchActivity : Activity() {
    private val main = Handler(Looper.getMainLooper())
    private var launched = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        launched = savedInstanceState?.getBoolean("launched") == true
    }

    override fun onPostResume() {
        super.onPostResume()
        if (launched) {
            finish()
            return
        }
        launched = true
        if (!VoiceForegroundService.hasMicrophone(this)) {
            startActivity(Intent(this, MainActivity::class.java).putExtra(MainActivity.EXTRA_LISTEN, true))
            finish()
            return
        }
        val action = intent.action ?: VoiceForegroundService.ACTION_LISTEN
        val service = VoiceForegroundService.intent(this, action)
        val result = runCatching {
            if (action == VoiceForegroundService.ACTION_LISTEN) startForegroundService(service) else startService(service)
        }
        if (result.isFailure) {
            startActivity(Intent(this, MainActivity::class.java).putExtra(MainActivity.EXTRA_LISTEN, true))
            finish()
        } else {
            main.postDelayed({ finish() }, 400)
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putBoolean("launched", launched)
        super.onSaveInstanceState(outState)
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        super.onDestroy()
    }
}

class VolumeChordAccessibilityService : AccessibilityService() {
    private val pressed = mutableMapOf<Int, Long>()
    private val consumed = mutableSetOf<Int>()

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit
    override fun onInterrupt() {
        pressed.clear()
        consumed.clear()
    }

    override fun onKeyEvent(event: KeyEvent): Boolean {
        val code = event.keyCode
        val other = when (code) {
            KeyEvent.KEYCODE_VOLUME_UP -> KeyEvent.KEYCODE_VOLUME_DOWN
            KeyEvent.KEYCODE_VOLUME_DOWN -> KeyEvent.KEYCODE_VOLUME_UP
            else -> return false
        }
        if (event.action == KeyEvent.ACTION_UP) {
            pressed.remove(code)
            return consumed.remove(code)
        }
        if (event.action != KeyEvent.ACTION_DOWN || event.repeatCount != 0) return code in consumed
        pressed[code] = event.eventTime
        val firstDown = pressed[other] ?: return false
        if (event.eventTime - firstDown !in 0..350 || other in consumed) return false
        // The first key goes through so ordinary volume changes still work.
        consumed.add(code)
        val action = if (listening == ListeningState.STOPPED) {
            VoiceForegroundService.ACTION_LISTEN
        } else VoiceForegroundService.ACTION_MUTE
        if (action == VoiceForegroundService.ACTION_MUTE &&
            runCatching { startService(VoiceForegroundService.intent(this, action)) }.isSuccess
        ) return true
        startActivity(Intent(this, TileLaunchActivity::class.java).setAction(action)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return true
    }
}
