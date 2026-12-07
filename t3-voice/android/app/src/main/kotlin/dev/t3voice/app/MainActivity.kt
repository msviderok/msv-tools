package dev.t3voice.app

import android.Manifest
import android.app.Application
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.runtime.getValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.t3voice.app.service.VoiceForegroundService
import dev.t3voice.app.ui.VoiceScreen
import kotlinx.coroutines.flow.MutableStateFlow

class VoiceViewModel(application: Application) : AndroidViewModel(application) {
    private val app = application as VoiceApplication
    val state = app.voiceState
    val settings = app.settings
    val service = MutableStateFlow<VoiceForegroundService?>(null)
    val permissionRevision = MutableStateFlow(0)
    fun refreshPermissions() { permissionRevision.value++ }
}

class MainActivity : ComponentActivity() {
    private val model by viewModels<VoiceViewModel>()
    private var bound = false
    private var listenOnResume = false
    private var listenAfterPermission = false
    private var learnAfterPermission: String? = null
    private val mic = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        model.refreshPermissions()
        val command = learnAfterPermission
        learnAfterPermission = null
        if (granted && command != null) model.service.value?.learnTrigger(command)
        if (granted && listenAfterPermission) startListening()
        else if (!granted && listenAfterPermission) model.service.value?.reportError("Microphone access is required to listen")
        else if (!granted && command != null) model.service.value?.reportError("Microphone access is required to learn a phrase")
        listenAfterPermission = false
    }
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        model.refreshPermissions()
    }
    private var bluetoothResult: ((Boolean) -> Unit)? = null
    private val bluetooth = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        model.refreshPermissions()
        bluetoothResult?.invoke(granted)
        bluetoothResult = null
    }

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            model.service.value = (binder as? VoiceForegroundService.LocalBinder)?.service
        }

        override fun onServiceDisconnected(name: ComponentName?) { model.service.value = null }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        bound = bindService(Intent(this, VoiceForegroundService::class.java), connection, Context.BIND_AUTO_CREATE)
        listenOnResume = intent.getBooleanExtra(EXTRA_LISTEN, false) && savedInstanceState == null
        setContent {
            val state by model.state.collectAsStateWithLifecycle()
            val settings by model.settings.collectAsStateWithLifecycle()
            val service by model.service.collectAsStateWithLifecycle()
            val revision by model.permissionRevision.collectAsStateWithLifecycle()
            VoiceScreen(
                state, settings, service, revision,
                listen = ::listen,
                learnTrigger = ::learnTrigger,
                requestMicrophone = { mic.launch(Manifest.permission.RECORD_AUDIO) },
                requestNotifications = {
                    if (Build.VERSION.SDK_INT >= 33) notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
                },
                requestBluetooth = { callback ->
                    bluetoothResult = callback
                    bluetooth.launch(Manifest.permission.BLUETOOTH_CONNECT)
                },
            )
        }
    }

    override fun onResume() {
        super.onResume()
        model.refreshPermissions()
    }

    override fun onPostResume() {
        super.onPostResume()
        if (listenOnResume) {
            listenOnResume = false
            listen()
        }
    }

    private fun listen() {
        if (VoiceForegroundService.hasMicrophone(this)) startListening() else {
            listenAfterPermission = true
            mic.launch(Manifest.permission.RECORD_AUDIO)
        }
    }

    private fun startListening() {
        runCatching {
            startForegroundService(VoiceForegroundService.intent(this, VoiceForegroundService.ACTION_LISTEN))
        }.onFailure { model.service.value?.reportError("Open T3 Voice to start microphone capture") }
    }

    private fun learnTrigger(command: String) {
        if (VoiceForegroundService.hasMicrophone(this)) {
            model.service.value?.learnTrigger(command)
        } else {
            learnAfterPermission = command
            mic.launch(Manifest.permission.RECORD_AUDIO)
        }
    }

    override fun onDestroy() {
        if (bound) unbindService(connection)
        model.service.value = null
        super.onDestroy()
    }

    companion object { const val EXTRA_LISTEN = "listen" }
}
