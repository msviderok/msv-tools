package dev.t3voice.app

import android.app.Application
import dev.t3voice.app.state.SettingsStore
import dev.t3voice.app.state.VoiceSettings
import dev.t3voice.app.state.VoiceState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.stateIn

class VoiceApplication : Application() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val settingsStore by lazy { SettingsStore(this) }
    val settings by lazy { settingsStore.settings.stateIn(scope, SharingStarted.Eagerly, VoiceSettings()) }
    internal val mutableVoiceState = MutableStateFlow(VoiceState())
    val voiceState = mutableVoiceState.asStateFlow()
}
