package dev.t3voice.app.network

import dev.t3voice.app.state.SpokenCommand
import dev.t3voice.app.state.VoiceCommands
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.ResponseBody

@Serializable
data class HealthResponse(
    val ok: Boolean,
    val whisperReachable: Boolean,
    val neuralTtsReachable: Boolean,
    val t3Available: Boolean,
    val appVersion: String? = null,
)

@Serializable
data class T3Thread(val id: String, val title: String, val status: String)

@Serializable
data class SendResponse(val threadId: String, val runId: String? = null, val status: String)

@Serializable
data class ThreadStatus(
    val title: String? = null,
    val status: String,
    val latestRunId: String? = null,
    val activeRunId: String? = null,
)

@Serializable
data class ThreadMessage(val role: String, val runId: String? = null, val text: String)

@Serializable
data class MobileThreadDetail(
    val threadId: String,
    val thread: ThreadStatus,
    val latestAssistantMessage: ThreadMessage? = null,
    val spokenSummary: String? = null,
    val latestSummary: String? = null,
)

@Serializable
data class VoiceCommandsPatch(
    val triggerSend: String? = null,
    val triggerSteer: String? = null,
    val triggerClear: String? = null,
    val triggerMute: String? = null,
    val triggerUnmute: String? = null,
    val triggerStop: String? = null,
    val silenceMs: Int? = null,
    val aliasesSend: List<String>? = null,
    val aliasesSteer: List<String>? = null,
    val aliasesClear: List<String>? = null,
    val aliasesMute: List<String>? = null,
    val aliasesUnmute: List<String>? = null,
    val aliasesStop: List<String>? = null,
    val triggerReadAloud: String? = null,
    val aliasesReadAloud: List<String>? = null,
) {
    companion object {
        fun aliases(command: SpokenCommand, phrases: List<String>) = when (command) {
            SpokenCommand.SEND -> VoiceCommandsPatch(aliasesSend = phrases)
            SpokenCommand.STEER -> VoiceCommandsPatch(aliasesSteer = phrases)
            SpokenCommand.CLEAR -> VoiceCommandsPatch(aliasesClear = phrases)
            SpokenCommand.MUTE -> VoiceCommandsPatch(aliasesMute = phrases)
            SpokenCommand.UNMUTE -> VoiceCommandsPatch(aliasesUnmute = phrases)
            SpokenCommand.STOP -> VoiceCommandsPatch(aliasesStop = phrases)
            SpokenCommand.READ_ALOUD -> VoiceCommandsPatch(aliasesReadAloud = phrases)
        }
    }
}

@Serializable
enum class MessageMode {
    @kotlinx.serialization.SerialName("auto") AUTO,
    @kotlinx.serialization.SerialName("steer") STEER,
}

@Serializable private data class Transcription(val text: String)
@Serializable private data class GatewayProblem(val error: String? = null, val spokenError: String? = null)
@Serializable private data class SendRequest(val threadId: String?, val text: String, val mode: MessageMode)
@Serializable private data class SpeechRequest(
    val text: String,
    val engine: String? = null,
    val voice: String? = null,
    val accent: String? = null,
    val style: String? = null,
    val speed: Float? = null,
)

class GatewayException(val status: Int, message: String, val spokenError: String? = null) : IOException(message)

class PcmStream(
    val sampleRate: Int,
    val channels: Int,
    val body: ResponseBody,
    private val call: Call,
) : java.io.Closeable {
    override fun close() {
        runCatching { body.close() }
        runCatching { call.cancel() }
    }
}

class MacGatewayClient(
    gatewayUrl: String,
    private val token: String,
    private val client: OkHttpClient = sharedClient,
) {
    private val origin = requireNotNull(gatewayUrl.trim().toHttpUrlOrNull()) {
        "Enter a valid Mac gateway URL"
    }.also {
        require(it.isHttps || it.host in setOf("localhost", "127.0.0.1", "::1")) {
            "Use the Mac gateway HTTPS URL"
        }
        require(it.username.isEmpty() && it.password.isEmpty() && it.query == null && it.fragment == null) {
            "Use a gateway URL without credentials, query, or fragment"
        }
    }

    init {
        require(token.isNotEmpty() && token.length <= 4096 && token.all { it in '!'..'~' }) {
            "Enter a valid Mac gateway bearer token"
        }
    }

    suspend fun health(): HealthResponse = get("health")

    suspend fun transcribe(wavBytes: ByteArray, promptHint: String?, bargeIn: Boolean): String =
        decode<Transcription>(
            request(
                "stt", 15, wavBytes.toRequestBody(wavType),
            ) {
                addQueryParameter("barge_in", bargeIn.toString())
                if (promptHint != null) addQueryParameter("prompt", promptHint)
            },
        ).text

    suspend fun synthesize(
        text: String, voice: String, accent: String, style: String, speed: Float, engine: String? = null,
    ): ByteArray = request("tts", 60, encode(SpeechRequest(text, engine, voice, accent, style, speed)), wav = true)

    suspend fun synthesizeStream(
        text: String, voice: String, accent: String, style: String, speed: Float, engine: String? = null,
    ): PcmStream = suspendCancellableCoroutine { continuation ->
        val url = origin.newBuilder().apply {
            if (origin.encodedPath.endsWith("/")) removePathSegment(origin.pathSize - 1)
            addPathSegments("mobile/tts/stream")
        }.build()
        val request = Request.Builder().url(url)
            .header("Authorization", "Bearer $token")
            .post(encode(SpeechRequest(text, engine, voice, accent, style, speed)))
            .build()
        val call = client.newCall(request)
        call.timeout().timeout(60, TimeUnit.SECONDS)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                continuation.resumeWithException(e)
            }

            override fun onResponse(call: Call, response: Response) {
                if (!response.isSuccessful) {
                    val detail = runCatching {
                        json.decodeFromString<GatewayProblem>(response.peekBody(4096).string()).error
                    }.getOrNull()
                    response.close()
                    continuation.resumeWithException(
                        GatewayException(response.code, detail ?: "Mac gateway returned HTTP ${response.code}"),
                    )
                    return
                }
                val payload = response.body
                val mediaType = payload?.contentType()
                if (payload == null || !(mediaType?.type.equals("audio", ignoreCase = true) &&
                        mediaType?.subtype.equals("pcm", ignoreCase = true))
                ) {
                    response.close()
                    continuation.resumeWithException(IOException("Mac gateway did not return PCM stream"))
                    return
                }
                val sampleRate = response.header("X-Sample-Rate")?.toIntOrNull()?.coerceIn(8000, 96000) ?: 24000
                val channels = response.header("X-Channels")?.toIntOrNull()?.coerceIn(1, 2) ?: 1
                continuation.resumeWith(Result.success(PcmStream(sampleRate, channels, payload, call)))
            }
        })
    }

    suspend fun listThreads(threadId: String? = null): List<T3Thread> = decode(request("t3/threads", 8) {
        if (threadId != null) addQueryParameter("threadId", threadId)
    })

    suspend fun sendMessage(threadId: String?, text: String, mode: MessageMode): SendResponse =
        decode(request("t3/send", 8, encode(SendRequest(threadId, text, mode))))

    suspend fun threadDetail(id: String): MobileThreadDetail =
        decode(request("t3/thread", 8) { addQueryParameter("id", id) })

    suspend fun latestThreadSummary(lockedThreadId: String?): String? {
        val id = lockedThreadId ?: listThreads().firstOrNull()?.id ?: return null
        val detail = threadDetail(id)
        return detail.latestSummary ?: detail.spokenSummary
    }

    suspend fun getConfig(): VoiceCommands = get("config")

    suspend fun patchConfig(patch: VoiceCommandsPatch): VoiceCommands =
        decode(request("config", 8, encode(patch)))

    private suspend inline fun <reified T> get(path: String): T = decode(request(path, 8))
    private inline fun <reified T> decode(bytes: ByteArray): T = json.decodeFromString(bytes.decodeToString())
    private inline fun <reified T> encode(value: T): RequestBody =
        json.encodeToString(value).toRequestBody(jsonType)

    private suspend fun request(
        path: String,
        timeoutSeconds: Long,
        body: RequestBody? = null,
        wav: Boolean = false,
        query: HttpUrl.Builder.() -> Unit = {},
    ): ByteArray = suspendCancellableCoroutine { continuation ->
        val url = origin.newBuilder().apply {
            if (origin.encodedPath.endsWith("/")) removePathSegment(origin.pathSize - 1)
            addPathSegments("mobile/$path")
            query()
        }.build()
        val request = Request.Builder().url(url)
            .header("Authorization", "Bearer $token")
            .apply { if (body != null) post(body) }
            .build()
        val call = client.newCall(request)
        call.timeout().timeout(timeoutSeconds, TimeUnit.SECONDS)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                continuation.resumeWithException(e)
            }

            override fun onResponse(call: Call, response: Response) {
                continuation.resumeWith(runCatching {
                    response.use {
                        if (!it.isSuccessful) {
                            val detail = runCatching {
                                json.decodeFromString<GatewayProblem>(it.peekBody(8192).string())
                            }.getOrNull()
                            throw GatewayException(
                                it.code,
                                detail?.error ?: "Mac gateway returned HTTP ${it.code}",
                                detail?.spokenError,
                            )
                        }
                        val payload = it.body ?: throw IOException("Empty Mac gateway response")
                        val mediaType = payload.contentType()
                        if (wav && !(mediaType?.type.equals("audio", ignoreCase = true) &&
                                (mediaType?.subtype.equals("wav", ignoreCase = true) ||
                                    mediaType?.subtype.equals("x-wav", ignoreCase = true) ||
                                    mediaType?.subtype.equals("wave", ignoreCase = true)))
                        ) {
                            throw IOException("Mac gateway did not return WAV audio")
                        }
                        payload.bytes()
                    }
                })
            }
        })
    }

    companion object {
        private val json = Json { ignoreUnknownKeys = true; explicitNulls = false }
        private val wavType = "audio/wav".toMediaType()
        private val jsonType = "application/json".toMediaType()
        private val sharedClient = OkHttpClient.Builder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .build()
    }
}
