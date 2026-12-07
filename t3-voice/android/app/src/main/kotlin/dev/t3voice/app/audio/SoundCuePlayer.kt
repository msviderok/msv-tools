package dev.t3voice.app.audio

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlin.math.sin

enum class Cue { START_LISTENING, STOP_LISTENING, MUTE, UNMUTE, SEND, CLEAR, STOP_SPEAKING, READ_ALOUD }

internal object ChimeSynth {
    const val SAMPLE_RATE = 44_100
    private data class Note(
        val frequency: Double, val onset: Double, val duration: Double, val gain: Double = 1.0,
    )

    fun render(cue: Cue): ShortArray {
        val notes = when (cue) {
            Cue.START_LISTENING -> listOf(Note(659.25, 0.0, .100), Note(880.0, .062, .142))
            Cue.STOP_LISTENING -> listOf(Note(783.99, 0.0, .100), Note(523.25, .074, .146))
            Cue.MUTE -> listOf(Note(587.33, 0.0, .078, .70), Note(440.0, .048, .108, .65))
            Cue.UNMUTE -> listOf(Note(440.0, 0.0, .063), Note(659.25, .038, .103))
            Cue.SEND -> listOf(Note(523.25, 0.0, .075), Note(659.25, .041, .075), Note(783.99, .082, .111))
            Cue.CLEAR -> listOf(Note(698.46, 0.0, .043, .68), Note(523.25, .026, .064, .60))
            Cue.STOP_SPEAKING -> listOf(Note(659.25, 0.0, .070))
            Cue.READ_ALOUD -> listOf(Note(587.33, 0.0, .086, .60), Note(739.99, .060, .126, .56))
        }
        val samples = DoubleArray(ceil(notes.maxOf { it.onset + it.duration } * SAMPLE_RATE).toInt())
        for (note in notes) {
            val onset = (note.onset * SAMPLE_RATE).toInt()
            val count = (note.duration * SAMPLE_RATE).toInt()
            for (frame in 0 until count) {
                val time = frame.toDouble() / SAMPLE_RATE
                val attack = .5 - .5 * cos(PI * (time / .004).coerceAtMost(1.0))
                val decay = exp(-5 * time / note.duration)
                val releaseTime = (count - 1 - frame).toDouble() / SAMPLE_RATE
                val release = .5 - .5 * cos(PI * (releaseTime / .012).coerceAtMost(1.0))
                val phase = 2 * PI * note.frequency * time
                val waveform = .88 * sin(phase) + .12 * sin(2 * phase)
                samples[onset + frame] += note.gain * attack * decay * release * waveform
            }
        }
        return ShortArray(samples.size) { index ->
            val sample = samples[index] * Short.MAX_VALUE
            val rounded = if (sample < 0) -(-sample).roundToInt() else sample.roundToInt()
            rounded.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        }
    }
}

class SoundCuePlayer {
    private val pcm by lazy { Cue.entries.associateWith(ChimeSynth::render) }
    private val handler = Handler(Looper.getMainLooper())
    private val players = ArrayDeque<AudioTrack>()

    fun play(cue: Cue) {
        val samples = pcm.getValue(cue)
        if (players.size == 3) release(players.first())
        val track = runCatching {
            AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(ChimeSynth.SAMPLE_RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STATIC)
                .setBufferSizeInBytes(samples.size * 2)
                .build()
        }.getOrNull() ?: return
        players.addLast(track)
        if (runCatching {
                check(track.write(samples, 0, samples.size) == samples.size)
                track.setVolume(.32f)
                track.play()
            }.isFailure) {
            release(track)
            return
        }
        handler.postDelayed({ release(track) }, samples.size * 1000L / ChimeSynth.SAMPLE_RATE + 100)
    }

    private fun release(track: AudioTrack) {
        if (players.remove(track)) track.release()
    }

    fun close() {
        handler.removeCallbacksAndMessages(null)
        while (players.isNotEmpty()) release(players.first())
    }
}
