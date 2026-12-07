package dev.t3voice.app.service

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Binder
import android.os.IBinder
import android.service.quicksettings.TileService
import androidx.lifecycle.LifecycleService
import androidx.lifecycle.lifecycleScope
import dev.t3voice.app.MainActivity
import dev.t3voice.app.R
import dev.t3voice.app.VoiceApplication
import dev.t3voice.app.audio.AudioCaptureManager
import dev.t3voice.app.audio.Cue
import dev.t3voice.app.audio.MediaCoordinator
import dev.t3voice.app.audio.SoundCuePlayer
import dev.t3voice.app.audio.TtsPlaybackEngine
import dev.t3voice.app.network.GatewayException
import dev.t3voice.app.network.MacGatewayClient
import dev.t3voice.app.network.MessageMode
import dev.t3voice.app.network.MobileThreadDetail
import dev.t3voice.app.network.VoiceCommandsPatch
import dev.t3voice.app.state.AliasLearningResult
import dev.t3voice.app.state.ListeningState
import dev.t3voice.app.state.ListeningState.LISTENING
import dev.t3voice.app.state.ListeningState.MUTED
import dev.t3voice.app.state.ListeningState.STOPPED
import dev.t3voice.app.state.SpokenCommand
import dev.t3voice.app.state.VoiceCommands
import dev.t3voice.app.state.VoiceSettings
import dev.t3voice.app.state.VoiceState
import dev.t3voice.app.trigger.TileLaunchActivity
import dev.t3voice.app.trigger.VoiceTileService
import dev.t3voice.app.widget.VoiceWidgetProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import uniffi.voice_android_ffi.AudioSegmentPayload
import uniffi.voice_android_ffi.ReadAloudMode
import uniffi.voice_android_ffi.SendMode
import uniffi.voice_android_ffi.TranscriptAction
import uniffi.voice_android_ffi.VoiceEngine
import uniffi.voice_android_ffi.cleanLearnedPhrase
import uniffi.voice_android_ffi.formatSpokenSummary

class VoiceForegroundService : LifecycleService() {
    inner class LocalBinder : Binder() {
        val service: VoiceForegroundService get() = this@VoiceForegroundService
    }

    private val app get() = application as VoiceApplication
    private val state get() = app.mutableVoiceState.value
    private var settings = VoiceSettings()
    private var engine: VoiceEngine? = null
    private lateinit var capture: AudioCaptureManager
    private lateinit var tts: TtsPlaybackEngine
    private lateinit var cues: SoundCuePlayer
    private lateinit var media: MediaCoordinator
    private lateinit var hud: OverlayHudController
    private lateinit var notifications: NotificationManager
    private var foreground = false
    private var listeningStartedAt = 0L
    private var starting: Job? = null
    private var learning: Job? = null
    private var readSummaryRequest: Job? = null
    private var listenAfterLearningCapture = false
    private val commandUpdates = Mutex()
    private var frames: Channel<ShortArray>? = null
    private var segments: Channel<AudioSegmentPayload>? = null
    private var pump: Job? = null
    private var recognition: Job? = null
    private var transcribing: Job? = null
    private var captureId = 0
    private var inputRevision = 0
    private var inputSilenced = false
    private var healthRefresh: Job? = null
    private var endpointRevision = 0
    private val progress = mutableMapOf<String, RunProgress>()

    override fun onCreate() {
        super.onCreate()
        notifications = getSystemService(NotificationManager::class.java)
        notifications.createNotificationChannel(
            NotificationChannel(NOTIFICATION_CHANNEL, "Voice controls", NotificationManager.IMPORTANCE_LOW),
        )
        notifications.createNotificationChannel(
            NotificationChannel(
                LISTENING_NOTIFICATION_CHANNEL,
                "Voice listening status",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
        )
        capture = AudioCaptureManager(this)
        cues = SoundCuePlayer()
        media = MediaCoordinator(this) { tts.stop() }
        tts = TtsPlaybackEngine(
            this, lifecycleScope,
            onSpeakingChanged = { speaking ->
                invalidateInput()
                engine?.setSpeaking(speaking)
                if (speaking) media.setReadAloud(settings.pauseMediaDuringReadAloud)
                else media.setReadAloud(false)
                update { it.copy(isSpeaking = speaking) }
            },
            onPlaybackChanged = { active -> update { it.copy(speechPending = active) } },
            onFallback = { log("Neural speech unavailable. Using Android speech.") },
            onError = { fail(it) },
        )
        hud = OverlayHudController(this) { x, y ->
            saveSettings { it.copy(hudOffsetX = x, hudOffsetY = y) }
        }
        lifecycleScope.launch {
            app.settingsStore.settings.collect(::applySettings)
        }
        lifecycleScope.launch {
            app.voiceState.collect { hud.render(it, settings) }
        }
        lifecycleScope.launch {
            app.voiceState
                .map { Triple(it.listening, it.isSpeaking, it.transcriptBuffer) }
                .distinctUntilChanged()
                .collect {
                    VoiceWidgetProvider.updateAll(this@VoiceForegroundService)
                    updateNotification()
                }
        }
        lifecycleScope.launch {
            while (isActive) {
                delay(20_000)
                if (settings.hasGateway) refresh()
            }
        }
        lifecycleScope.launch {
            while (isActive) {
                if (settings.hasGateway) pollThreads()
                delay(2_500)
            }
        }
    }

    override fun onBind(intent: Intent): IBinder {
        super.onBind(intent)
        return LocalBinder()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        when (intent?.action) {
            ACTION_LISTEN -> {
                if (!hasMicrophone(this)) {
                    fail("Grant microphone access to start listening")
                    stopSelf()
                } else if (foreground || startMicrophoneForeground()) {
                    if (state.listening == STOPPED && starting?.isActive != true) {
                        if (state.recordingLearning) {
                            listenAfterLearningCapture = true
                        } else {
                            starting = lifecycleScope.launch {
                                applySettings(app.settingsStore.settings.first())
                                startCapture(LISTENING, Cue.START_LISTENING)
                            }
                        }
                    }
                }
            }
            ACTION_STOP -> stopListening()
            ACTION_MUTE -> toggleMute()
            ACTION_STOP_SPEAKING -> stopSpeaking()
        }
        return START_NOT_STICKY
    }

    private fun startMicrophoneForeground(): Boolean {
        return try {
            startForeground(NOTIFICATION_ID, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            foreground = true
            true
        } catch (error: RuntimeException) {
            fail("Android could not start the microphone. Open T3 Voice and try Listen.")
            stopSelf()
            false
        }
    }

    private fun applySettings(next: VoiceSettings) {
        val previous = settings
        settings = next
        update { it.copy(lockedThreadId = next.lockedThreadId) }
        val endpointChanged = previous.gatewayUrl != next.gatewayUrl || previous.bearerToken != next.bearerToken
        if (endpointChanged || previous.lockedThreadId != next.lockedThreadId) {
            readSummaryRequest?.cancel()
        }
        if (endpointChanged) {
            endpointRevision++
            progress.clear()
            update {
                it.copy(
                    gatewayReachable = false, whisperReachable = false, neuralTtsReachable = false,
                    t3Available = false, threads = emptyList(), lastSpokenSummary = null, error = null,
                )
            }
            tts.stop()
            if (next.hasGateway) refresh() else healthRefresh?.cancel()
        }
        if (state.listening != STOPPED &&
            (endpointChanged || (previous.useBluetoothMic != next.useBluetoothMic && state.listening == LISTENING))
        ) {
            startCapture(state.listening)
        } else if (previous.commands != next.commands) {
            engine?.updateConfig(next.commands.native())
            invalidateInput()
            engine?.resetVad()
        }
        media.setDictation(state.listening == LISTENING && !inputSilenced && next.pauseMediaDuringDictation)
        media.setReadAloud(state.isSpeaking && next.pauseMediaDuringReadAloud)
        hud.render(state, next)
    }

    private fun startCapture(mode: ListeningState, cue: Cue? = null) {
        if (state.recordingLearning) return
        stopCapture()
        val gateway = try {
            settings.gateway()
        } catch (error: IllegalArgumentException) {
            fail(error.userMessage())
            stopListening(playCue = false)
            return
        }
        val id = captureId
        try {
            engine = VoiceEngine(settings.commands.native()).apply {
                if (mode == MUTED) {
                    // UniFFI exposes standby through its transcript action, so seed it before enabling playback.
                    val standby = "voice standby control"
                    updateConfig(VoiceCommands(triggerMute = standby).native())
                    check(processTranscript(standby, 0u, false).action == TranscriptAction.Mute)
                    updateConfig(settings.commands.native())
                }
                setBuffer(state.transcriptBuffer)
                setSpeaking(state.isSpeaking)
            }
            val pcm = Channel<ShortArray>(12)
            val audioSegments = Channel<AudioSegmentPayload>(6)
            frames = pcm
            segments = audioSegments
            if (mode == LISTENING && state.listening != LISTENING) {
                listeningStartedAt = System.currentTimeMillis()
            }
            update { it.copy(listening = mode, inputLevel = 0f, error = null) }
            val wantsBluetooth = mode == LISTENING && settings.useBluetoothMic
            val bluetooth = capture.start(
                wantsBluetooth,
                onFrame = { pcm.trySend(it) },
                onSilenced = { silenced ->
                    if (captureId == id && silenced != inputSilenced) onMicrophoneSilenced(silenced)
                },
                onFailure = {
                    if (captureId == id) {
                        fail(it)
                        stopListening(playCue = false)
                    }
                },
            )
            pump = lifecycleScope.launch {
                for (frame in pcm) {
                    if (inputSilenced) continue
                    val pushed = engine?.pushPcmI16(frame.asList()) ?: continue
                    update { it.copy(inputLevel = pushed.inputLevel) }
                    for (segment in pushed.segments) {
                        if (audioSegments.trySend(segment).isFailure) fail("Speech transcription queue is full")
                    }
                }
            }
            recognition = lifecycleScope.launch {
                for (segment in audioSegments) {
                    val request = launch {
                        val revision = inputRevision
                        val snapshot = settings
                        try {
                            val text = gateway.transcribe(
                                segment.wavBytes,
                                if (segment.bargeIn) null else snapshot.commands.prompt(mode == MUTED),
                                segment.bargeIn,
                            )
                            if (captureId == id && inputRevision == revision && !inputSilenced) {
                                handleTranscript(text, segment)
                            }
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (error: Exception) {
                            if (captureId == id && inputRevision == revision && !segment.bargeIn) {
                                fail("Transcription failed: ${error.userMessage()}")
                            }
                        }
                    }
                    transcribing = request
                    request.join()
                    if (transcribing === request) transcribing = null
                }
            }
            val message = when {
                mode == MUTED -> "Standby · say “${settings.commands.triggerUnmute}” to resume"
                wantsBluetooth && !bluetooth -> "Listening · Bluetooth mic unavailable, using Pixel mic"
                bluetooth -> "Listening · Bluetooth mic"
                else -> "Listening"
            }
            if (cue != null) playCue(cue)
            log(message)
            media.setDictation(mode == LISTENING && settings.pauseMediaDuringDictation)
            refreshTile()
        } catch (error: LinkageError) {
            fail("Native voice engine could not load")
            stopListening(playCue = false)
        } catch (error: Exception) {
            fail(error.message ?: "Microphone could not start")
            stopListening(playCue = false)
        }
    }

    private fun invalidateInput() {
        inputRevision++
        transcribing?.cancel()
        segments?.let { queue -> while (queue.tryReceive().isSuccess) Unit }
        frames?.let { queue -> while (queue.tryReceive().isSuccess) Unit }
    }

    private fun onMicrophoneSilenced(silenced: Boolean) {
        inputSilenced = silenced
        invalidateInput()
        engine?.resetVad()
        update { it.copy(inputLevel = 0f) }
        log(if (silenced) "Microphone paused by Android or another app" else state.listening.label)
        media.setDictation(!silenced && state.listening == LISTENING && settings.pauseMediaDuringDictation)
        updateNotification()
    }

    private fun handleTranscript(text: String, segment: AudioSegmentPayload) {
        val native = engine ?: return
        val outcome = native.processTranscript(text, segment.speechEpoch, segment.bargeIn)
        when (val action = outcome.action) {
            TranscriptAction.Ignored -> Unit
            is TranscriptAction.Appended -> {
                update { it.copy(transcriptBuffer = action.buffer, error = null) }
                log("Heard: ${text.trim()}")
            }
            is TranscriptAction.Send -> {
                val mode = if (action.mode == SendMode.STEER) MessageMode.STEER else MessageMode.AUTO
                update { it.copy(transcriptBuffer = native.getBuffer()) }
                send(action.text, mode, outcome.readAloud ?: ReadAloudMode.DEFAULT)
            }
            TranscriptAction.Clear -> clear()
            TranscriptAction.Mute -> startCapture(MUTED, Cue.MUTE)
            TranscriptAction.Unmute -> startCapture(LISTENING, Cue.UNMUTE)
            TranscriptAction.StopListening -> stopListening()
            TranscriptAction.StopSpeaking -> stopSpeaking()
            TranscriptAction.ReadAloud -> readLatestSummary()
        }
    }

    fun toggleMute() {
        when (state.listening) {
            LISTENING -> startCapture(MUTED, Cue.MUTE)
            MUTED -> startCapture(LISTENING, Cue.UNMUTE)
            STOPPED -> Unit
        }
    }

    private fun stopCapture() {
        captureId++
        inputSilenced = false
        pump?.cancel()
        recognition?.cancel()
        transcribing = null
        frames?.close()
        segments?.close()
        frames = null
        segments = null
        capture.stop()
        engine?.close()
        engine = null
    }

    fun stopListening(playCue: Boolean = true) {
        starting?.cancel()
        readSummaryRequest?.cancel()
        listenAfterLearningCapture = false
        learning?.cancel()
        val wasListening = state.listening != STOPPED
        stopCapture()
        media.setDictation(false)
        update { it.copy(listening = STOPPED, inputLevel = 0f) }
        if (wasListening) {
            if (playCue) playCue(Cue.STOP_LISTENING)
            if (playCue) log("Stopped")
        }
        if (foreground) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            foreground = false
            if (wasListening && playCue) notifications.notify(NOTIFICATION_ID, idleNotification())
        }
        if (wasListening && playCue) {
            lifecycleScope.launch {
                delay(350)
                if (!foreground) stopSelf()
            }
        } else {
            stopSelf()
        }
        refreshTile()
    }

    fun editTranscript(text: String) {
        engine?.setBuffer(text)
        update { it.copy(transcriptBuffer = text) }
    }

    fun clear() {
        engine?.clearBuffer()
        update { it.copy(transcriptBuffer = "", error = null) }
        playCue(Cue.CLEAR)
        log("Transcript cleared")
    }

    fun sendBuffer(mode: MessageMode) {
        if (state.sending) return
        val draft = state.transcriptBuffer.trim()
        if (draft.isEmpty()) return
        editTranscript("")
        send(draft, mode, ReadAloudMode.DEFAULT)
    }

    private fun send(text: String, mode: MessageMode, readAloud: ReadAloudMode) {
        if (state.sending) {
            restoreDraft(text)
            fail("A message is already being sent")
            return
        }
        update { it.copy(sending = true, error = null) }
        val snapshot = settings
        val revision = endpointRevision
        val session = captureId
        lifecycleScope.launch {
            try {
                val gateway = snapshot.gateway()
                val selected = snapshot.lockedThreadId
                // Snapshot the selected thread before a fast run can complete.
                val baseline = selected?.let { id ->
                    progress[id]?.baseline ?: optionalDetail(gateway, id)
                }
                val result = gateway.sendMessage(selected, text, mode)
                if (revision != endpointRevision) {
                    log("Message accepted by the previous Mac gateway")
                    return@launch
                }
                val run = progress.getOrPut(result.threadId, ::RunProgress)
                val matchingBaseline = baseline.takeIf { selected == result.threadId } ?: run.baseline
                run.expect(RunProgress.Pending(result.runId, matchingBaseline, readAloud))
                playCue(Cue.SEND)
                if (captureId == session && snapshot.autoMuteAfterSend && state.listening == LISTENING) {
                    startCapture(MUTED)
                }
                log("Sent · ${result.status}")
                if (result.status == "started") {
                    selectStartedThread(snapshot, result.threadId, revision)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                restoreDraft(text)
                val spokenError = (error as? GatewayException)?.spokenError
                if (spokenError == null) {
                    fail("Send failed: ${error.userMessage()}")
                } else {
                    fail(spokenError)
                    tts.speak(spokenError, settings, systemOnly = true)
                }
            } finally {
                update { it.copy(sending = false) }
            }
        }
    }

    private suspend fun selectStartedThread(snapshot: VoiceSettings, threadId: String, revision: Int) {
        try {
            app.settingsStore.update { current ->
                if (current.gatewayUrl == snapshot.gatewayUrl && current.bearerToken == snapshot.bearerToken) {
                    current.copy(lockedThreadId = threadId)
                } else {
                    current
                }
            }
            if (revision == endpointRevision) refresh(settings.copy(lockedThreadId = threadId))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            fail("Thread started. Could not save selection: ${error.userMessage()}")
        }
    }

    private fun restoreDraft(text: String) {
        editTranscript(listOf(text, state.transcriptBuffer).filter(String::isNotBlank).joinToString(" "))
    }

    private suspend fun optionalDetail(gateway: MacGatewayClient, id: String): MobileThreadDetail? =
        try {
            withSpokenSummary(gateway.threadDetail(id))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }

    private suspend fun pollThreads() {
        if (!state.t3Available || state.sending) return
        val revision = endpointRevision
        val selected = settings.lockedThreadId
        val ids = (listOfNotNull(selected) + progress.filterValues { it.hasPending }.keys).distinct()
        if (ids.isEmpty()) return
        val gateway = try {
            settings.gateway()
        } catch (_: IllegalArgumentException) {
            return
        }
        for (id in ids) {
            val detail = optionalDetail(gateway, id) ?: continue
            if (revision != endpointRevision || state.sending) return
            if (id != settings.lockedThreadId && progress[id]?.hasPending != true) continue
            val hadPending = progress[id]?.hasPending == true
            val completion = progress.getOrPut(id, ::RunProgress).observe(detail) ?: continue
            update { it.copy(lastSpokenSummary = completion.summary) }
            log("T3 run completed · ${detail.thread.title ?: id}")
            if (hadPending && completion.mode != ReadAloudMode.SKIP && settings.readAloudOnComplete) {
                tts.speak(completion.summary, settings, enqueue = true)
            }
        }
    }

    private fun withSpokenSummary(detail: MobileThreadDetail): MobileThreadDetail {
        val thread = detail.thread
        if (detail.spokenSummary != null || thread.activeRunId != null) return detail
        if (thread.status != "completed" && thread.status != "failed") return detail
        val reply = detail.latestAssistantMessage ?: return detail
        if (reply.runId != thread.latestRunId) return detail
        val summary = formatSpokenSummary(thread.title, reply.text, thread.status == "failed")
        return detail.copy(spokenSummary = summary.ifBlank { null })
    }

    fun readLatestSummary() {
        readSummaryRequest?.cancel()
        state.lastSpokenSummary?.let { summary ->
            playSummary(summary)
            return
        }
        val snapshot = settings
        readSummaryRequest = lifecycleScope.launch {
            val fetched = try {
                if (snapshot.hasGateway) snapshot.gateway().latestThreadSummary(snapshot.lockedThreadId) else null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            val summary = state.lastSpokenSummary ?: fetched
            if (summary.isNullOrBlank()) {
                dismissError()
                log("Nothing to read aloud yet")
                return@launch
            }
            update { it.copy(lastSpokenSummary = summary) }
            playSummary(summary)
        }
    }

    private fun playSummary(summary: String) {
        if (settings.autoMuteAfterSend && state.listening == LISTENING) startCapture(MUTED)
        dismissError()
        log("Reading aloud")
        playCue(Cue.READ_ALOUD)
        tts.speak(summary, settings)
    }

    fun testVoice() {
        tts.speak("Hello. This is how T3 Voice sounds with your current settings.", settings)
    }

    fun stopSpeaking() {
        readSummaryRequest?.cancel()
        val active = state.speechPending || state.isSpeaking
        tts.stop()
        if (active) {
            playCue(Cue.STOP_SPEAKING)
            log("Stopped reading")
        }
    }

    fun testConnection(snapshot: VoiceSettings) {
        lifecycleScope.launch {
            try {
                val health = snapshot.gateway().health()
                check(health.ok) { "Mac gateway is unavailable" }
                app.settingsStore.update {
                    it.copy(gatewayUrl = snapshot.gatewayUrl, bearerToken = snapshot.bearerToken)
                }
                update {
                    it.copy(
                        gatewayReachable = true, whisperReachable = health.whisperReachable,
                        neuralTtsReachable = health.neuralTtsReachable, t3Available = health.t3Available,
                        error = null,
                    )
                }
                log("Mac gateway connected")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail("Connection test failed: ${error.userMessage()}")
            }
        }
    }

    fun refresh(snapshot: VoiceSettings = settings, userInitiated: Boolean = false) {
        healthRefresh?.cancel()
        val revision = endpointRevision
        healthRefresh = lifecycleScope.launch {
            try {
                val gateway = snapshot.gateway()
                val health = gateway.health()
                if (revision != endpointRevision) return@launch
                update {
                    it.copy(
                        gatewayReachable = health.ok, whisperReachable = health.whisperReachable,
                        neuralTtsReachable = health.neuralTtsReachable, t3Available = health.t3Available,
                        error = if (userInitiated) null else it.error,
                    )
                }
                if (userInitiated) log(if (health.ok) "Mac gateway connected" else "Mac gateway is unavailable")
                if (!health.t3Available) {
                    update { it.copy(threads = emptyList()) }
                } else {
                    try {
                        val threads = try {
                            gateway.listThreads(snapshot.lockedThreadId)
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (error: Exception) {
                            if (snapshot.lockedThreadId == null) throw error
                            gateway.listThreads()
                        }
                        if (revision == endpointRevision) update { it.copy(threads = threads) }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        if (revision == endpointRevision) {
                            update { it.copy(t3Available = false, threads = emptyList()) }
                        }
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (revision != endpointRevision) return@launch
                update {
                    it.copy(
                        gatewayReachable = false, whisperReachable = false, neuralTtsReachable = false,
                        t3Available = false, threads = emptyList(),
                    )
                }
                if (userInitiated) fail("Connection test failed: ${error.userMessage()}")
            }
        }
    }

    fun syncCommands(snapshot: VoiceSettings) {
        lifecycleScope.launch {
            try {
                commandUpdates.withLock {
                    val commands = snapshot.gateway().getConfig()
                    app.settingsStore.update { current ->
                        current.copy(gatewayUrl = snapshot.gatewayUrl, bearerToken = snapshot.bearerToken, commands = commands)
                    }
                }
                dismissError()
                log("Spoken commands synced from Mac")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail("Command sync failed: ${error.userMessage()}")
            }
        }
    }

    fun saveCommands(commands: VoiceCommands, updateMac: Boolean) {
        if (SpokenCommand.entries.any { commands.phrase(it).isBlank() }) {
            fail("Each spoken command needs a phrase")
            return
        }
        lifecycleScope.launch {
            try {
                val synced = commandUpdates.withLock {
                    val snapshot = app.settingsStore.settings.first()
                    val merged = snapshot.commands.withPhrasesFrom(commands)
                    val synced = updateMac && snapshot.hasGateway
                    val saved = if (synced) {
                        snapshot.gateway().patchConfig(
                            VoiceCommandsPatch(
                                merged.triggerSend, merged.triggerSteer,
                                merged.triggerClear, merged.triggerMute, merged.triggerUnmute, merged.triggerStop,
                                merged.silenceMs, merged.aliasesSend, merged.aliasesSteer,
                                merged.aliasesClear, merged.aliasesMute, merged.aliasesUnmute, merged.aliasesStop,
                                triggerReadAloud = merged.triggerReadAloud,
                                aliasesReadAloud = merged.aliasesReadAloud,
                            ),
                        )
                    } else merged
                    app.settingsStore.update { it.copy(commands = saved) }
                    synced
                }
                dismissError()
                log(if (synced) "Commands saved on Pixel and Mac" else "Commands saved on Pixel")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail("Could not save spoken commands: ${error.userMessage()}")
            }
        }
    }

    fun learnTrigger(command: String) {
        if (state.learningCommand != null || starting?.isActive == true) return
        val target = SpokenCommand.fromId(command)
        if (!hasMicrophone(this) || !settings.hasGateway) {
            val message = if (!hasMicrophone(this)) "Microphone access is required to learn a phrase"
            else "Connect to the Mac gateway to learn a phrase"
            learnedFeedback(command, message)
            return
        }
        val snapshot = settings
        val mode = state.listening
        update { it.copy(learningCommand = command, recordingLearning = true, lastLearnedFeedback = null, inputLevel = 0f) }
        learning = lifecycleScope.launch {
            try {
                val wav = try {
                    tts.stop()
                    stopCapture()
                    capture.recordSample(mode != MUTED && snapshot.useBluetoothMic)
                } finally {
                    update { it.copy(recordingLearning = false) }
                    val startListening = listenAfterLearningCapture
                    listenAfterLearningCapture = false
                    if (currentCoroutineContext().isActive) {
                        if (startListening) startCapture(LISTENING, Cue.START_LISTENING)
                        else if (mode != STOPPED) startCapture(mode)
                    }
                }
                val heard = snapshot.gateway().transcribe(wav, snapshot.commands.prompt(muted = false), bargeIn = false)
                val phrase = cleanLearnedPhrase(heard)
                if (phrase.isEmpty()) {
                    learnedFeedback(command, "No phrase heard. Try again.")
                    return@launch
                }
                lateinit var result: AliasLearningResult
                changeAliases(target, snapshot, onSaved = {
                    learnedFeedback(command, "Heard: “$phrase” (${result.feedback})")
                }) { aliases ->
                    result = AliasLearningResult.forPhrase(aliases, phrase)
                    if (result == AliasLearningResult.ADDED) aliases + phrase else aliases
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: LinkageError) {
                learnedFeedback(command, "Native voice engine could not load")
            } catch (error: Exception) {
                learnedFeedback(command, "Could not learn phrase: ${error.userMessage()}")
            } finally {
                update { it.copy(learningCommand = null) }
            }
        }
    }

    fun removeAlias(command: String, phrase: String) = editAliases(command) { aliases ->
        aliases.filterNot { it.equals(phrase, ignoreCase = true) }
    }

    fun clearAliases(command: String) = editAliases(command) { emptyList() }

    private fun editAliases(command: String, edit: (List<String>) -> List<String>) {
        lifecycleScope.launch {
            try {
                changeAliases(SpokenCommand.fromId(command), settings, edit = edit)
                if (state.lastLearnedCommand == command) update { it.copy(lastLearnedFeedback = null) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail("Could not update learned phrases: ${error.userMessage()}")
            }
        }
    }

    private suspend fun changeAliases(
        command: SpokenCommand,
        snapshot: VoiceSettings,
        onSaved: () -> Unit = {},
        edit: (List<String>) -> List<String>,
    ) = commandUpdates.withLock {
        val previous = app.settingsStore.settings.first().commands.aliases(command)
        val aliases = edit(previous)
        app.settingsStore.update { current ->
            check(current.gatewayUrl == snapshot.gatewayUrl && current.bearerToken == snapshot.bearerToken) {
                "Mac gateway changed. Try again."
            }
            if (previous == aliases) current else current.copy(commands = current.commands.withAliases(command, aliases))
        }
        onSaved()
        if (previous != aliases && snapshot.hasGateway) {
            try {
                snapshot.gateway().patchConfig(VoiceCommandsPatch.aliases(command, aliases))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                log("Learned phrases saved on Pixel. Mac sync failed: ${error.userMessage()}")
            }
        }
    }

    private fun learnedFeedback(command: String, feedback: String) {
        update { it.copy(lastLearnedCommand = command, lastLearnedFeedback = feedback) }
    }

    fun saveSettings(transform: (VoiceSettings) -> VoiceSettings) {
        lifecycleScope.launch {
            try {
                app.settingsStore.update(transform)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail("Could not save settings: ${error.userMessage()}")
            }
        }
    }

    fun reportError(message: String) = fail(message)

    fun dismissError() = update { it.copy(error = null) }

    private fun fail(message: String) {
        update { it.copy(error = message) }
        log(message)
    }

    private fun log(message: String) {
        update { it.copy(statusMessage = message, eventLog = (listOf(message) + it.eventLog).take(30)) }
    }

    private fun Exception.userMessage(): String = message ?: javaClass.simpleName

    private fun update(transform: (VoiceState) -> VoiceState) = app.mutableVoiceState.update(transform)

    private fun playCue(cue: Cue) {
        if (settings.soundCuesEnabled) cues.play(cue)
    }

    private fun refreshTile() {
        TileService.requestListeningState(this, ComponentName(this, VoiceTileService::class.java))
    }

    private fun updateNotification() {
        if (foreground) notifications.notify(NOTIFICATION_ID, notification())
    }

    private fun notification(): Notification {
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
        )
        val state = state
        val muteLabel = if (state.listening == MUTED) "Unmute" else "Mute"
        val title = when {
            state.isSpeaking -> "Reading aloud"
            state.listening == STOPPED -> "Starting microphone"
            else -> state.listening.label
        }
        val transcript = state.transcriptBuffer.trim().takeLast(240)
        val content = transcript.ifEmpty {
            when {
                state.isSpeaking -> "Speaking response"
                state.listening == MUTED -> "Muted — say ${settings.commands.triggerUnmute}"
                state.listening == STOPPED -> "Preparing to listen"
                inputSilenced -> "Microphone paused by Android or another app"
                else -> "Microphone active"
            }
        }
        return Notification.Builder(this, LISTENING_NOTIFICATION_CHANNEL)
            .setSmallIcon(R.drawable.ic_voice)
            .setContentTitle("T3 Voice · $title")
            .setContentText(content)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setUsesChronometer(state.listening == LISTENING)
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Stop", notificationAction(ACTION_STOP)).build())
            .addAction(Notification.Action.Builder(null, muteLabel, notificationAction(ACTION_MUTE)).build())
            .addAction(Notification.Action.Builder(null, "Stop speaking", notificationAction(ACTION_STOP_SPEAKING)).build())
            .apply {
                if (state.listening == LISTENING) setWhen(listeningStartedAt)
                if (transcript.isNotEmpty()) setStyle(Notification.BigTextStyle().bigText(transcript))
            }
            .build()
    }

    private fun idleNotification(): Notification {
        val listen = PendingIntent.getActivity(
            this, 1,
            Intent(this, TileLaunchActivity::class.java).setAction(ACTION_LISTEN),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, NOTIFICATION_CHANNEL)
            .setSmallIcon(R.drawable.ic_voice)
            .setContentTitle("T3 Voice")
            .setContentText("Microphone stopped")
            .setOnlyAlertOnce(true)
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Listen", listen).build())
            .build()
    }

    private fun notificationAction(action: String): PendingIntent = PendingIntent.getService(
        this, 0, intent(this, action), PendingIntent.FLAG_IMMUTABLE,
    )

    override fun onDestroy() {
        learning?.cancel()
        stopCapture()
        tts.close()
        media.close()
        cues.close()
        hud.close()
        update {
            it.copy(
                listening = STOPPED, inputLevel = 0f, isSpeaking = false, speechPending = false, sending = false,
                learningCommand = null, recordingLearning = false,
            )
        }
        refreshTile()
        VoiceWidgetProvider.updateAll(this)
        super.onDestroy()
    }

    companion object {
        private const val NOTIFICATION_CHANNEL = "voice-controls"
        private const val LISTENING_NOTIFICATION_CHANNEL = "voice-listening-status"
        private const val NOTIFICATION_ID = 731
        const val ACTION_LISTEN = "dev.t3voice.action.LISTEN"
        const val ACTION_STOP = "dev.t3voice.action.STOP"
        const val ACTION_MUTE = "dev.t3voice.action.MUTE"
        const val ACTION_STOP_SPEAKING = "dev.t3voice.action.STOP_SPEAKING"

        fun hasMicrophone(context: Context): Boolean =
            context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

        fun intent(context: Context, action: String): Intent =
            Intent(context, VoiceForegroundService::class.java).setAction(action)
    }
}
