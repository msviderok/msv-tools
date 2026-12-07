package dev.t3voice.app.audio

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull

class AudioCaptureManager(context: Context) {
    private val audio = context.getSystemService(AudioManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var capture: Capture? = null
    private var previousMode: Int? = null

    private class Capture(
        val recorder: AudioRecord,
        val echo: AcousticEchoCanceler?,
        val noise: NoiseSuppressor?,
        val callback: AudioManager.AudioRecordingCallback,
    ) {
        val running = AtomicBoolean(true)
        var reader: Thread? = null
    }

    suspend fun recordSample(useBluetoothMic: Boolean): ByteArray {
        val frames = Channel<ShortArray>(Channel.UNLIMITED)
        try {
            start(
                useBluetoothMic,
                onFrame = { frames.trySend(it) },
                onSilenced = { silenced ->
                    if (silenced) frames.close(IllegalStateException("Microphone paused by Android or another app"))
                },
                onFailure = { frames.close(IllegalStateException(it)) },
            )
            val samples = ShortArray(RATE * 5 / 2)
            val wave = withTimeoutOrNull(4_000) {
                var offset = 0
                while (offset < samples.size) {
                    val frame = frames.receive()
                    val count = minOf(frame.size, samples.size - offset)
                    frame.copyInto(samples, offset, endIndex = count)
                    offset += count
                }
                PcmWave(RATE, 1, samples).encode()
            }
            return checkNotNull(wave) { "Microphone sample timed out" }
        } finally {
            frames.cancel()
            stop()
        }
    }

    @SuppressLint("MissingPermission")
    fun start(
        useBluetoothMic: Boolean,
        onFrame: (ShortArray) -> Unit,
        onSilenced: (Boolean) -> Unit,
        onFailure: (String) -> Unit,
    ): Boolean {
        stop()
        val bluetooth = useBluetoothMic && openBluetoothRoute()
        val minimum = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        require(minimum > 0) { "This device cannot record 16 kHz mono audio" }
        val recorder = AudioRecord.Builder()
            .setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(maxOf(minimum, FRAME * 8))
            .build()
        val echo = runCatching {
            if (AcousticEchoCanceler.isAvailable()) AcousticEchoCanceler.create(recorder.audioSessionId) else null
        }.getOrNull()
        val noise = runCatching {
            if (NoiseSuppressor.isAvailable()) NoiseSuppressor.create(recorder.audioSessionId) else null
        }.getOrNull()
        val callback = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
                if (capture?.recorder !== recorder) return
                val own = configs.firstOrNull { it.clientAudioSessionId == recorder.audioSessionId }
                if (own != null) onSilenced(own.isClientSilenced)
            }
        }
        val session = Capture(recorder, echo, noise, callback)
        capture = session
        try {
            check(recorder.state == AudioRecord.STATE_INITIALIZED) { "Microphone initialization failed" }
            if (!bluetooth) {
                val builtIn = audio.getDevices(AudioManager.GET_DEVICES_INPUTS)
                    .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
                if (builtIn != null) recorder.setPreferredDevice(builtIn)
            }
            runCatching { echo?.enabled = true }
            runCatching { noise?.enabled = true }
            recorder.registerAudioRecordingCallback({ main.post(it) }, callback)
            recorder.startRecording()
            check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) { "Microphone could not start" }
            session.reader = Thread({
                try {
                    android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
                    val frame = ShortArray(FRAME)
                    while (session.running.get()) {
                        val count = recorder.read(frame, 0, frame.size, AudioRecord.READ_BLOCKING)
                        if (!session.running.get()) break
                        if (count < 0) {
                            main.post {
                                if (capture === session) onFailure("Microphone read failed ($count)")
                            }
                            break
                        }
                        if (count > 0) onFrame(frame.copyOf(count))
                    }
                } finally {
                    runCatching { session.echo?.release() }
                    runCatching { session.noise?.release() }
                    runCatching { recorder.release() }
                }
            }, "t3-voice-capture").apply { start() }
        } catch (error: Exception) {
            stop()
            throw error
        }
        return bluetooth
    }

    @SuppressLint("MissingPermission")
    private fun openBluetoothRoute(): Boolean = runCatching {
        val device = audio.availableCommunicationDevices.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO || it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
        } ?: return false
        previousMode = audio.mode
        audio.mode = AudioManager.MODE_IN_COMMUNICATION
        if (audio.setCommunicationDevice(device)) true else {
            closeBluetoothRoute()
            false
        }
    }.getOrElse {
        closeBluetoothRoute()
        false
    }

    private fun closeBluetoothRoute() {
        val mode = previousMode ?: return
        previousMode = null
        runCatching { audio.clearCommunicationDevice() }
        runCatching { audio.mode = mode }
    }

    fun stop() {
        val session = capture
        capture = null
        if (session != null) {
            session.running.set(false)
            val record = session.recorder
            runCatching { record.unregisterAudioRecordingCallback(session.callback) }
            runCatching { record.stop() }
            if (session.reader == null) {
                runCatching { session.echo?.release() }
                runCatching { session.noise?.release() }
                runCatching { record.release() }
            }
        }
        closeBluetoothRoute()
    }

    companion object {
        private const val RATE = 16_000
        private const val FRAME = 320
    }
}
