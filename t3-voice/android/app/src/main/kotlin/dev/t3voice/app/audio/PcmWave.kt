package dev.t3voice.app.audio

import java.nio.ByteBuffer
import java.nio.ByteOrder

internal data class PcmWave(val rate: Int, val channels: Int, val samples: ShortArray) {
    fun encode(): ByteArray {
        val blockAlign = channels * Short.SIZE_BYTES
        val dataLength = samples.size * Short.SIZE_BYTES
        return ByteBuffer.allocate(44 + dataLength).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".encodeToByteArray())
            putInt(36 + dataLength)
            put("WAVEfmt ".encodeToByteArray())
            putInt(16)
            putShort(1)
            putShort(channels.toShort())
            putInt(rate)
            putInt(rate * blockAlign)
            putShort(blockAlign.toShort())
            putShort(16)
            put("data".encodeToByteArray())
            putInt(dataLength)
            asShortBuffer().put(samples)
        }.array()
    }

    companion object {
        fun decode(bytes: ByteArray): PcmWave {
            val data = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            fun tag() = ByteArray(4).also { data.get(it) }.decodeToString()
            require(data.remaining() >= 12 && tag() == "RIFF") { "Invalid WAV header" }
            data.int
            require(tag() == "WAVE") { "Invalid WAV format" }
            var rate = 0
            var channels = 0
            var samples: ShortArray? = null
            while (data.remaining() >= 8) {
                val name = tag()
                val length = data.int
                require(length in 0..data.remaining()) { "Truncated WAV chunk" }
                val end = data.position() + length
                when (name) {
                    "fmt " -> {
                        require(length >= 16 && data.short.toInt() == 1) { "Expected PCM WAV audio" }
                        channels = data.short.toInt()
                        rate = data.int
                        data.int
                        data.short
                        require(data.short.toInt() == 16) { "Expected 16-bit WAV audio" }
                    }
                    "data" -> {
                        require(length % 2 == 0) { "Invalid PCM length" }
                        samples = ShortArray(length / 2).also { data.asShortBuffer().get(it) }
                    }
                }
                data.position(end + if (length % 2 == 1 && end < data.limit()) 1 else 0)
            }
            val pcm = requireNotNull(samples) { "WAV audio is missing samples" }
            require(rate in 8000..192000 && channels in 1..2 && pcm.isNotEmpty() && pcm.size % channels == 0) {
                "Unsupported WAV audio format"
            }
            return PcmWave(rate, channels, pcm)
        }
    }
}
