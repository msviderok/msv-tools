package dev.t3voice.app.state

import android.content.Context
import androidx.datastore.preferences.core.*
import androidx.datastore.preferences.preferencesDataStore
import dev.t3voice.app.network.MacGatewayClient
import java.io.IOException
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.map
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonIgnoreUnknownKeys
import uniffi.voice_android_ffi.VoiceTriggerConfig

enum class SpokenCommand(val label: String) {
    SEND("Send"), STEER("Steer"), CLEAR("Clear transcript"),
    MUTE("Mute"), UNMUTE("Unmute"), STOP("Stop listening"), READ_ALOUD("Read aloud");

    companion object {
        fun fromId(id: String): SpokenCommand = valueOf(id.uppercase())
    }
}

internal enum class AliasLearningResult(val feedback: String) {
    ADDED("added"),
    DUPLICATE("already learned"),
    LIMIT_REACHED("20 phrase limit reached");

    companion object {
        private const val MAX_ALIASES = 20
        private val wordSeparators = Regex("[^\\p{L}\\p{N}]+")

        private fun key(phrase: String) = phrase.lowercase().replace(wordSeparators, " ").trim()

        fun forPhrase(aliases: List<String>, phrase: String): AliasLearningResult {
            val phraseKey = key(phrase)
            return when {
                aliases.any { key(it) == phraseKey } -> DUPLICATE
                aliases.size >= MAX_ALIASES -> LIMIT_REACHED
                else -> ADDED
            }
        }
    }
}

@OptIn(ExperimentalSerializationApi::class)
@JsonIgnoreUnknownKeys
@Serializable
data class VoiceCommands(
    val triggerSend: String = "go on, mate",
    val triggerSteer: String = "steer",
    val triggerClear: String = "scratch that",
    val triggerMute: String = "mute",
    val triggerUnmute: String = "unmute",
    val triggerStop: String = "stop, mate",
    val silenceMs: Int = 700,
    val aliasesSend: List<String> = emptyList(),
    val aliasesSteer: List<String> = emptyList(),
    val aliasesClear: List<String> = emptyList(),
    val aliasesMute: List<String> = emptyList(),
    val aliasesUnmute: List<String> = emptyList(),
    val aliasesStop: List<String> = emptyList(),
    val triggerReadAloud: String = "read aloud",
    val aliasesReadAloud: List<String> = emptyList(),
) {
    fun native() = VoiceTriggerConfig(
        triggerSend, triggerSteer, triggerClear,
        triggerMute, triggerUnmute, triggerStop, silenceMs.toULong(),
        aliasesSend, aliasesSteer, aliasesClear, aliasesMute, aliasesUnmute, aliasesStop,
        triggerReadAloud = triggerReadAloud, aliasesReadAloud = aliasesReadAloud,
    )

    fun phrase(command: SpokenCommand) = when (command) {
        SpokenCommand.SEND -> triggerSend
        SpokenCommand.STEER -> triggerSteer
        SpokenCommand.CLEAR -> triggerClear
        SpokenCommand.MUTE -> triggerMute
        SpokenCommand.UNMUTE -> triggerUnmute
        SpokenCommand.STOP -> triggerStop
        SpokenCommand.READ_ALOUD -> triggerReadAloud
    }

    fun withPhrase(command: SpokenCommand, phrase: String) = when (command) {
        SpokenCommand.SEND -> copy(triggerSend = phrase)
        SpokenCommand.STEER -> copy(triggerSteer = phrase)
        SpokenCommand.CLEAR -> copy(triggerClear = phrase)
        SpokenCommand.MUTE -> copy(triggerMute = phrase)
        SpokenCommand.UNMUTE -> copy(triggerUnmute = phrase)
        SpokenCommand.STOP -> copy(triggerStop = phrase)
        SpokenCommand.READ_ALOUD -> copy(triggerReadAloud = phrase)
    }

    fun aliases(command: SpokenCommand) = when (command) {
        SpokenCommand.SEND -> aliasesSend
        SpokenCommand.STEER -> aliasesSteer
        SpokenCommand.CLEAR -> aliasesClear
        SpokenCommand.MUTE -> aliasesMute
        SpokenCommand.UNMUTE -> aliasesUnmute
        SpokenCommand.STOP -> aliasesStop
        SpokenCommand.READ_ALOUD -> aliasesReadAloud
    }

    fun withAliases(command: SpokenCommand, aliases: List<String>) = when (command) {
        SpokenCommand.SEND -> copy(aliasesSend = aliases)
        SpokenCommand.STEER -> copy(aliasesSteer = aliases)
        SpokenCommand.CLEAR -> copy(aliasesClear = aliases)
        SpokenCommand.MUTE -> copy(aliasesMute = aliases)
        SpokenCommand.UNMUTE -> copy(aliasesUnmute = aliases)
        SpokenCommand.STOP -> copy(aliasesStop = aliases)
        SpokenCommand.READ_ALOUD -> copy(aliasesReadAloud = aliases)
    }

    fun withPhrasesFrom(source: VoiceCommands) = copy(
        triggerSend = source.triggerSend, triggerSteer = source.triggerSteer,
        triggerClear = source.triggerClear,
        triggerMute = source.triggerMute, triggerUnmute = source.triggerUnmute,
        triggerStop = source.triggerStop, silenceMs = source.silenceMs,
        triggerReadAloud = source.triggerReadAloud,
    )

    fun prompt(muted: Boolean): String {
        val phrases = if (muted) {
            listOf(triggerUnmute, "Un mute", "On mute", "And mute") + aliasesUnmute
        } else {
            SpokenCommand.entries.flatMap { listOf(phrase(it)) + aliases(it) }
        }
        return phrases.distinctBy(String::lowercase).joinToString(". ", postfix = ".")
    }
}

data class VoiceSettings(
    val gatewayUrl: String = "",
    val bearerToken: String = "",
    val commands: VoiceCommands = VoiceCommands(),
    val autoMuteAfterSend: Boolean = true,
    val readAloudOnComplete: Boolean = false,
    val soundCuesEnabled: Boolean = true,
    val showTeleprompterHud: Boolean = false,
    val hudOffsetX: Int = 0,
    val hudOffsetY: Int = 72,
    val pauseMediaDuringReadAloud: Boolean = true,
    val pauseMediaDuringDictation: Boolean = true,
    val useBluetoothMic: Boolean = false,
    val speechVoice: String = "aiden",
    val speechAccent: String = "en-us",
    val speechEngine: String = "qwen3",
    val speechStyle: String = "conversational",
    val speechSpeed: Float = 1f,
    val lockedThreadId: String? = null,
) {
    fun gateway() = MacGatewayClient(gatewayUrl, bearerToken)
    val hasGateway get() = gatewayUrl.isNotBlank() && bearerToken.isNotBlank()
}

private val Context.settingsDataStore by preferencesDataStore("voice_settings")

class SettingsStore(context: Context) {
    private val data = context.applicationContext.settingsDataStore

    val settings = data.data.catch { error ->
        if (error is IOException) emit(emptyPreferences()) else throw error
    }.map(::read)

    suspend fun update(transform: (VoiceSettings) -> VoiceSettings) {
        data.edit { preferences ->
            val value = transform(read(preferences))
            with(preferences) {
                this[gatewayUrl] = value.gatewayUrl
                this[bearerToken] = value.bearerToken
                this[commands] = Json.encodeToString(value.commands)
                this[autoMute] = value.autoMuteAfterSend
                this[readAloud] = value.readAloudOnComplete
                this[cues] = value.soundCuesEnabled
                this[hud] = value.showTeleprompterHud
                this[hudX] = value.hudOffsetX
                this[hudY] = value.hudOffsetY
                this[pauseSpeaking] = value.pauseMediaDuringReadAloud
                this[pauseDictation] = value.pauseMediaDuringDictation
                this[bluetooth] = value.useBluetoothMic
                this[voice] = value.speechVoice
                this[accent] = value.speechAccent
                this[engine] = value.speechEngine
                this[style] = value.speechStyle
                this[speed] = value.speechSpeed.coerceIn(0.75f, 1.5f)
                if (value.lockedThreadId == null) remove(thread) else this[thread] = value.lockedThreadId
            }
        }
    }

    private fun read(prefs: Preferences) = VoiceSettings(
        gatewayUrl = prefs[gatewayUrl].orEmpty(),
        bearerToken = prefs[bearerToken].orEmpty(),
        commands = prefs[commands]?.let {
            runCatching { Json.decodeFromString<VoiceCommands>(it) }.getOrNull()
        } ?: VoiceCommands(),
        autoMuteAfterSend = prefs[autoMute] ?: true,
        readAloudOnComplete = prefs[readAloud] ?: false,
        soundCuesEnabled = prefs[cues] ?: true,
        showTeleprompterHud = prefs[hud] ?: false,
        hudOffsetX = prefs[hudX] ?: 0,
        hudOffsetY = prefs[hudY] ?: 72,
        pauseMediaDuringReadAloud = prefs[pauseSpeaking] ?: true,
        pauseMediaDuringDictation = prefs[pauseDictation] ?: true,
        useBluetoothMic = prefs[bluetooth] ?: false,
        speechVoice = prefs[voice] ?: "aiden",
        speechAccent = prefs[accent] ?: "en-us",
        speechEngine = prefs[engine] ?: "qwen3",
        speechStyle = prefs[style] ?: "conversational",
        speechSpeed = (prefs[speed] ?: 1f).coerceIn(0.75f, 1.5f),
        lockedThreadId = prefs[thread],
    )

    private companion object {
        val gatewayUrl = stringPreferencesKey("gateway_url")
        val bearerToken = stringPreferencesKey("bearer_token")
        val commands = stringPreferencesKey("spoken_commands")
        val autoMute = booleanPreferencesKey("auto_mute_after_send")
        val readAloud = booleanPreferencesKey("read_aloud_on_complete")
        val cues = booleanPreferencesKey("sound_cues_enabled")
        val hud = booleanPreferencesKey("show_teleprompter_hud")
        val hudX = intPreferencesKey("hud_offset_x")
        val hudY = intPreferencesKey("hud_offset_y")
        val pauseSpeaking = booleanPreferencesKey("pause_media_during_read_aloud")
        val pauseDictation = booleanPreferencesKey("pause_media_during_dictation")
        val bluetooth = booleanPreferencesKey("use_bluetooth_mic")
        val engine = stringPreferencesKey("speech_engine")
        val voice = stringPreferencesKey("speech_voice")
        val accent = stringPreferencesKey("speech_accent")
        val style = stringPreferencesKey("speech_style")
        val speed = floatPreferencesKey("speech_speed")
        val thread = stringPreferencesKey("locked_thread_id")
    }
}
