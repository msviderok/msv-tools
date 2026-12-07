package dev.t3voice.app

import dev.t3voice.app.audio.ChimeSynth
import dev.t3voice.app.audio.Cue
import dev.t3voice.app.audio.PcmWave
import dev.t3voice.app.state.AliasLearningResult
import dev.t3voice.app.state.SpokenCommand
import dev.t3voice.app.state.VoiceCommands
import dev.t3voice.app.state.VoiceSettings
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.ceil
import kotlinx.serialization.json.Json
import org.junit.Assert.*
import org.junit.Test

class AudioAndSettingsTest {
    @Test fun chimesPreserveDesktopNoteDurationsAndAttack() {
        val durations = mapOf(
            Cue.START_LISTENING to .062 + .142,
            Cue.STOP_LISTENING to .074 + .146,
            Cue.MUTE to .048 + .108,
            Cue.UNMUTE to .038 + .103,
            Cue.SEND to .082 + .111,
            Cue.CLEAR to .026 + .064,
            Cue.STOP_SPEAKING to .070,
            Cue.READ_ALOUD to .060 + .126,
        )
        val hashes = mutableSetOf<Int>()
        for (cue in Cue.entries) {
            val pcm = ChimeSynth.render(cue)
            assertEquals(ceil(durations.getValue(cue) * 44_100).toInt(), pcm.size)
            assertEquals(0, pcm.first().toInt())
            assertEquals(0, pcm.last().toInt())
            assertTrue(pcm.maxOf { abs(it.toInt()) } > 10_000)
            assertTrue(hashes.add(pcm.contentHashCode()))
        }
    }

    @Test fun decodeWaveWithPaddedAncillaryChunk() {
        val wav = ByteBuffer.allocate(58).order(ByteOrder.LITTLE_ENDIAN)
        wav.put("RIFF".encodeToByteArray()).putInt(50).put("WAVE".encodeToByteArray())
        wav.put("JUNK".encodeToByteArray()).putInt(1).put(5).put(0)
        wav.put("fmt ".encodeToByteArray()).putInt(16).putShort(1).putShort(1)
        wav.putInt(24000).putInt(48000).putShort(2).putShort(16)
        wav.put("data".encodeToByteArray()).putInt(4).putShort(72).putShort(-255)
        val wave = PcmWave.decode(wav.array())
        assertEquals(24000, wave.rate)
        assertEquals(1, wave.channels)
        assertArrayEquals(shortArrayOf(72, -255), wave.samples)
    }

    @Test fun defaultsMatchDesktopCommandProtocolAndKeepBluetoothOptIn() {
        val settings = VoiceSettings()
        assertFalse(settings.useBluetoothMic)
        assertTrue(settings.autoMuteAfterSend)
        assertTrue(settings.readAloudOnComplete)
        assertEquals(1f, settings.speechSpeed, 0f)
        val defaults = VoiceCommands()
        val native = defaults.native()
        assertEquals("go on, mate", native.triggerSend)
        assertEquals("steer", native.triggerSteer)
        assertEquals("scratch that", native.triggerClear)
        assertEquals("mute", native.triggerMute)
        assertEquals("unmute", native.triggerUnmute)
        assertEquals("stop, mate", native.triggerStop)
        assertEquals("read aloud", native.triggerReadAloud)
        assertEquals(700uL, native.silenceMs)
        assertEquals("resume. Un mute. On mute. And mute.", defaults.copy(triggerUnmute = "resume").prompt(true))
    }

    @Test fun learningWaveIs16KhzMonoPcm() {
        val samples = ShortArray(40_000) { (it - 20_000).toShort() }
        val wav = PcmWave(16_000, 1, samples).encode()
        assertEquals(80_044, wav.size)
        val decoded = PcmWave.decode(wav)
        assertEquals(16_000, decoded.rate)
        assertEquals(1, decoded.channels)
        assertArrayEquals(samples, decoded.samples)
    }

    @Test fun learnedPhrasesSurviveSettingsSerializationAndReachNativeConfig() {
        val learned = SpokenCommand.entries.fold(VoiceCommands()) { commands, command ->
            commands.withAliases(command, listOf("learned ${command.name.lowercase()}"))
        }
        val edited = learned.withPhrase(SpokenCommand.READ_ALOUD, "read the reply")
        val restored = Json.decodeFromString<VoiceCommands>(Json.encodeToString(edited))
        assertEquals(edited, restored)
        val native = restored.native()
        assertEquals("read the reply", native.triggerReadAloud)
        assertEquals(
            SpokenCommand.entries.map(restored::aliases),
            listOf(
                native.aliasesSend, native.aliasesSteer, native.aliasesClear,
                native.aliasesMute, native.aliasesUnmute, native.aliasesStop, native.aliasesReadAloud,
            ),
        )
        val saved = Json.decodeFromString<VoiceCommands>("""{"triggerSend":"send","retiredCommand":"old phrase"}""")
        assertEquals("send", saved.triggerSend)
        assertEquals(emptyList<String>(), saved.aliasesSend)
        assertEquals("read aloud", saved.triggerReadAloud)
        assertTrue(saved.aliasesReadAloud.isEmpty())
        assertTrue(restored.prompt(false).contains("read the reply. learned read_aloud."))
        assertFalse(restored.prompt(true).contains("read the reply"))
        assertEquals(edited, learned.withPhrasesFrom(edited))
    }

    @Test fun learningDeduplicatesPhrasesAndCapsEachListAtTwenty() {
        val aliases = List(19) { "phrase $it" } + "grow old, mate"
        assertEquals(AliasLearningResult.DUPLICATE, AliasLearningResult.forPhrase(aliases, "GROW OLD MATE"))
        assertEquals(AliasLearningResult.LIMIT_REACHED, AliasLearningResult.forPhrase(aliases, "go on"))
        assertEquals(AliasLearningResult.ADDED, AliasLearningResult.forPhrase(aliases.dropLast(1), "go on"))
    }
}
