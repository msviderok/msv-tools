package dev.t3voice.app.audio

import android.content.Context
import android.media.AudioFormat
import android.media.AudioTrack
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import dev.t3voice.app.network.PcmStream
import dev.t3voice.app.state.VoiceSettings
import java.text.BreakIterator
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

class TtsPlaybackEngine(
    private val context: Context,
    private val scope: CoroutineScope,
    private val onSpeakingChanged: (Boolean) -> Unit,
    private val onPlaybackChanged: (Boolean) -> Unit,
    private val onFallback: () -> Unit,
    private val onError: (String) -> Unit,
) {
    private var playback: Job? = null
    private var systemTts: TextToSpeech? = null
    private var initialized: CompletableDeferred<Int>? = null
    private var speaking = false
    @Volatile private var activeStream: PcmStream? = null
    @Volatile private var activeTrack: AudioTrack? = null

    private data class Speech(val chunks: List<String>, val settings: VoiceSettings, val systemOnly: Boolean)

    private val playbackLock = Mutex()
    private val pending = ArrayDeque<Speech>()
    private var revision = 0

    fun speak(text: String, settings: VoiceSettings, enqueue: Boolean = false, systemOnly: Boolean = false) {
        val chunks = speechChunks(text)
        if (chunks.isEmpty()) return
        if (!enqueue) stop()
        pending.addLast(Speech(chunks, settings, systemOnly))
        if (playback?.isActive == true) return
        val requested = ++revision
        onPlaybackChanged(true)
        playback = scope.launch {
            playbackLock.withLock {
                try {
                    while (pending.isNotEmpty()) {
                        val speech = pending.removeFirst()
                        play(speech)
                        changeSpeaking(false)
                    }
                } finally {
                    changeSpeaking(false)
                    if (requested == revision) onPlaybackChanged(false)
                }
            }
        }
    }

    private suspend fun play(speech: Speech) {
        val settings = speech.settings
        var neural = settings.hasGateway && !speech.systemOnly
        try {
            for (chunk in speech.chunks) {
                if (neural) {
                    val stream = try {
                        settings.gateway().synthesizeStream(
                            chunk, settings.speechVoice, settings.speechAccent,
                            settings.speechStyle, settings.speechSpeed, settings.speechEngine,
                        )
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        neural = false
                        onFallback()
                        null
                    }
                    if (stream != null) {
                        stream.use { playPcmStream(it, settings.speechSpeed) }
                        continue
                    }
                }
                playSystem(chunk, settings)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            onError(error.message ?: "Could not play speech")
        }
    }

    private suspend fun playPcmStream(stream: PcmStream, speed: Float) {
        val channels = if (stream.channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val minimum = AudioTrack.getMinBufferSize(stream.sampleRate, channels, AudioFormat.ENCODING_PCM_16BIT)
        check(minimum > 0) { "PCM playback format unavailable" }
        val track = AudioTrack.Builder()
            .setAudioAttributes(speechAttributes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(stream.sampleRate).setChannelMask(channels)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(minimum, 16384))
            .build()
        activeStream = stream
        activeTrack = track
        try {
            check(track.state == AudioTrack.STATE_INITIALIZED) { "PCM playback initialization failed" }
            val clampedSpeed = speed.coerceIn(0.8f, 1.4f)
            if (clampedSpeed != 1f) {
                runCatching { track.playbackParams = track.playbackParams.setSpeed(clampedSpeed) }
            }
            changeSpeaking(true)
            track.play()
            var totalBytes = 0L
            withContext(Dispatchers.IO) {
                val input = stream.body.byteStream()
                val buf = ByteArray(8192)
                val frameBytes = stream.channels * 2
                var pendingByte: Byte? = null
                while (true) {
                    ensureActive()
                    val startOffset = if (pendingByte != null) {
                        buf[0] = pendingByte!!
                        pendingByte = null
                        1
                    } else 0
                    val read = try {
                        input.read(buf, startOffset, buf.size - startOffset)
                    } catch (e: java.io.IOException) {
                        ensureActive()
                        throw e
                    }
                    if (read <= 0) break
                    val total = startOffset + read
                    val aligned = (total / frameBytes) * frameBytes
                    if (aligned < total) pendingByte = buf[aligned]
                    var offset = 0
                    while (offset < aligned) {
                        ensureActive()
                        val written = track.write(buf, offset, aligned - offset, AudioTrack.WRITE_BLOCKING)
                        if (written < 0) {
                            ensureActive()
                            error("PCM playback failed ($written)")
                        }
                        offset += written
                        totalBytes += written
                    }
                }
                ensureActive()
                track.stop()
                val frames = totalBytes / frameBytes
                var lastHead = track.playbackHeadPosition.toUInt().toLong()
                var unchangedPolls = 0
                while (lastHead < frames && track.playState != AudioTrack.PLAYSTATE_STOPPED) {
                    delay(15)
                    val head = track.playbackHeadPosition.toUInt().toLong()
                    if (head == lastHead) {
                        if (++unchangedPolls >= 10) break
                    } else {
                        lastHead = head
                        unchangedPolls = 0
                    }
                }
            }
        } finally {
            if (activeTrack === track) activeTrack = null
            if (activeStream === stream) activeStream = null
            runCatching { track.pause() }
            runCatching { track.flush() }
            track.release()
        }
    }

    private suspend fun playWave(wave: PcmWave) {
        val channels = if (wave.channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val minimum = AudioTrack.getMinBufferSize(wave.rate, channels, AudioFormat.ENCODING_PCM_16BIT)
        check(minimum > 0) { "WAV playback format unavailable" }
        val track = AudioTrack.Builder()
            .setAudioAttributes(speechAttributes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(wave.rate).setChannelMask(channels)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(minimum)
            .build()
        try {
            check(track.state == AudioTrack.STATE_INITIALIZED) { "WAV playback initialization failed" }
            changeSpeaking(true)
            track.play()
            withContext(Dispatchers.IO) {
                withTimeout(wave.samples.size.toLong() * 1000 / wave.channels / wave.rate + 5_000) {
                    var offset = 0
                    while (offset < wave.samples.size) {
                        ensureActive()
                        val count = track.write(
                            wave.samples, offset, wave.samples.size - offset, AudioTrack.WRITE_NON_BLOCKING,
                        )
                        check(count >= 0) { "WAV playback failed ($count)" }
                        if (count == 0) delay(12) else offset += count
                    }
                    track.stop()
                    val frames = wave.samples.size / wave.channels
                    var lastHead = track.playbackHeadPosition.toUInt().toLong()
                    var unchangedPolls = 0
                    while (lastHead < frames && track.playState != AudioTrack.PLAYSTATE_STOPPED) {
                        delay(15)
                        val head = track.playbackHeadPosition.toUInt().toLong()
                        if (head == lastHead) {
                            // Some Android HALs stop a few frames short of `frames` or reset to 0 after drain.
                            if (++unchangedPolls >= 10) break
                        } else {
                            lastHead = head
                            unchangedPolls = 0
                        }
                    }
                }
            }
        } catch (timeout: kotlinx.coroutines.TimeoutCancellationException) {
            throw IllegalStateException("WAV playback stalled", timeout)
        } finally {
            runCatching { track.pause() }
            runCatching { track.flush() }
            track.release()
        }
    }

    private suspend fun playSystem(text: String, settings: VoiceSettings) {
        val engine = systemTts ?: run {
            val ready = CompletableDeferred<Int>()
            initialized = ready
            TextToSpeech(context) { ready.complete(it) }.also { systemTts = it }
        }
        val initStatus = try {
            withTimeout(6_000) { initialized?.await() }
        } catch (error: Exception) {
            runCatching { engine.shutdown() }
            if (systemTts === engine) systemTts = null
            initialized = null
            if (error is kotlinx.coroutines.TimeoutCancellationException) {
                throw IllegalStateException("Android text-to-speech timed out", error)
            }
            throw error
        }
        if (initStatus != TextToSpeech.SUCCESS) {
            runCatching { engine.shutdown() }
            if (systemTts === engine) systemTts = null
            initialized = null
            throw IllegalStateException("Android text-to-speech is unavailable")
        }
        try {
            engine.setAudioAttributes(speechAttributes)
            val locale = Locale.forLanguageTag(settings.speechAccent)
            if (engine.setLanguage(locale) < TextToSpeech.LANG_AVAILABLE) engine.setLanguage(Locale.US)
            engine.setSpeechRate(settings.speechSpeed)
            val id = UUID.randomUUID().toString()
            val finished = CompletableDeferred<Unit>()
            engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) = Unit
                override fun onDone(utteranceId: String?) {
                    if (utteranceId == id) finished.complete(Unit)
                }

                override fun onStop(utteranceId: String?, interrupted: Boolean) {
                    if (utteranceId == id) finished.complete(Unit)
                }

                @Suppress("OVERRIDE_DEPRECATION")
                override fun onError(utteranceId: String?) {
                    if (utteranceId == id) finished.completeExceptionally(IllegalStateException("Android speech failed"))
                }
            })
            changeSpeaking(true)
            check(engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, id) == TextToSpeech.SUCCESS) {
                "Android speech could not start"
            }
            withTimeout(60_000) { finished.await() }
        } catch (timeout: kotlinx.coroutines.TimeoutCancellationException) {
            throw IllegalStateException("Android speech timed out", timeout)
        } finally {
            engine.stop()
            engine.setOnUtteranceProgressListener(null)
        }
    }

    private fun changeSpeaking(value: Boolean) {
        if (speaking == value) return
        speaking = value
        onSpeakingChanged(value)
    }

    fun stop() {
        revision++
        pending.clear()
        playback?.cancel()
        playback = null
        activeTrack?.let { track ->
            runCatching { track.pause() }
            runCatching { track.flush() }
        }
        activeStream?.let { stream ->
            runCatching { stream.close() }
        }
        systemTts?.stop()
        onPlaybackChanged(false)
    }

    fun close() {
        stop()
        systemTts?.shutdown()
        systemTts = null
        changeSpeaking(false)
    }

    private fun speechChunks(text: String): List<String> {
        val maxChunkLength = 1200
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return emptyList()
        if (trimmed.length <= maxChunkLength) return listOf(trimmed)
        val sentences = BreakIterator.getSentenceInstance(Locale.ENGLISH).apply { setText(trimmed) }
        val result = mutableListOf<String>()
        var chunk = ""
        var start = sentences.first()
        var end = sentences.next()
        while (end != BreakIterator.DONE) {
            var sentence = trimmed.substring(start, end).trim()
            if (chunk.isNotEmpty() && chunk.length + sentence.length + 1 > maxChunkLength) {
                result += chunk
                chunk = ""
            }
            while (sentence.length > maxChunkLength) {
                val lastSpace = sentence.lastIndexOf(' ', maxChunkLength)
                val split = if (lastSpace > 0) lastSpace else if (sentence[maxChunkLength - 1].isHighSurrogate()) maxChunkLength - 1 else maxChunkLength
                result += sentence.take(split)
                sentence = sentence.drop(split).trimStart()
            }
            chunk = listOf(chunk, sentence).filter(String::isNotEmpty).joinToString(" ")
            start = end
            end = sentences.next()
        }
        if (chunk.isNotEmpty()) result += chunk
        return result
    }
}
