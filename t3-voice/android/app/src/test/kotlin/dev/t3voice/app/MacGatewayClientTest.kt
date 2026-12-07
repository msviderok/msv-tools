package dev.t3voice.app

import dev.t3voice.app.network.*
import dev.t3voice.app.state.VoiceCommands
import dev.t3voice.app.state.SpokenCommand
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

class MacGatewayClientTest {
    @get:Rule val server = MockWebServer()
    private val gateway get() = MacGatewayClient(server.url("/").toString(), "voice-test")

    @Test fun healthDecodesCamelCaseAndAuthenticates() = runBlocking<Unit> {
        json("""{"ok":true,"whisperReachable":true,"neuralTtsReachable":false,"t3Available":true}""")
        assertEquals(HealthResponse(true, true, false, true), gateway.health())
        assertRequest("GET", "/mobile/health")
    }

    @Test fun transcriptionSendsRawWavAndEncodedQuery() = runBlocking {
        json("""{"text":"hello"}""")
        val wav = "RIFF0000WAVE".encodeToByteArray()
        assertEquals("hello", gateway.transcribe(wav, "custom & prompt", true))
        val request = assertRequest("POST", "/mobile/stt")
        assertEquals("audio/wav", request.getHeader("Content-Type"))
        assertEquals("true", request.requestUrl?.queryParameter("barge_in"))
        assertEquals("custom & prompt", request.requestUrl?.queryParameter("prompt"))
        assertArrayEquals(wav, request.body.readByteArray())
    }

    @Test fun speechSendsPreferencesAndReadsBinaryWav() = runBlocking {
        val wav = byteArrayOf(1, 2, 3)
        server.enqueue(MockResponse().setHeader("Content-Type", "audio/wav").setBody(Buffer().write(wav)))
        assertArrayEquals(wav, gateway.synthesize("Hi", "ryan", "en-gb", "warm", 1.25f))
        val data = assertRequest("POST", "/mobile/tts").body.readUtf8()
        assertEquals(
            Json.parseToJsonElement("""{"text":"Hi","voice":"ryan","accent":"en-gb","style":"warm","speed":1.25}"""),
            Json.parseToJsonElement(data),
        )
    }

    @Test fun threadsSendAndDetailUseGatewayShapes() = runBlocking {
        json("""[{"id":"t-1","title":"Voice","status":"running"}]""")
        assertEquals(listOf(T3Thread("t-1", "Voice", "running")), gateway.listThreads())
        assertRequest("GET", "/mobile/t3/threads")

        json("""{"threadId":"t-1","status":"queued"}""")
        assertEquals(SendResponse("t-1", null, "queued"), gateway.sendMessage("t-1", "Hello", MessageMode.STEER))
        val send = assertRequest("POST", "/mobile/t3/send").body.readUtf8()
        assertEquals(
            Json.parseToJsonElement("""{"threadId":"t-1","text":"Hello","mode":"steer"}"""),
            Json.parseToJsonElement(send),
        )

        json("""{"threadId":"t-1","thread":{"title":"Voice","status":"completed","latestRunId":"r-2","activeRunId":null},"latestAssistantMessage":{"role":"assistant","runId":"r-2","text":"Done"},"spokenSummary":"Summary"}""")
        val detail = gateway.threadDetail("t-1")
        val request = assertRequest("GET", "/mobile/t3/thread")
        assertEquals("t-1", request.requestUrl?.queryParameter("id"))
        assertEquals("r-2", detail.thread.latestRunId)
        assertEquals("Done", detail.latestAssistantMessage?.text)
        assertEquals("Summary", detail.spokenSummary)
    }

    @Test fun newThreadResponseCanRefreshItsProject() = runBlocking {
        json("""{"threadId":"cli:new","runId":"run-1","status":"started"}""")
        val result = gateway.sendMessage("old", "new thread in voice fix audio", MessageMode.AUTO)
        assertEquals(SendResponse("cli:new", "run-1", "started"), result)
        assertRequest("POST", "/mobile/t3/send")

        json("""[{"id":"cli:new","title":"Fix audio","status":"running"}]""")
        assertEquals(result.threadId, gateway.listThreads(result.threadId).single().id)
        val request = assertRequest("GET", "/mobile/t3/threads")
        assertEquals("cli:new", request.requestUrl?.queryParameter("threadId"))
    }

    @Test fun newThreadRejectionIncludesSpokenFeedback() = runBlocking {
        val spokenError = "Say a prompt after the project name to start a new thread."
        server.enqueue(MockResponse().setResponseCode(422).setBody(
            """{"error":"Send rejected","spokenError":"$spokenError"}""",
        ))
        val error = try {
            gateway.sendMessage("old", "new thread in voice", MessageMode.AUTO)
            throw AssertionError("Expected a gateway error")
        } catch (error: GatewayException) {
            error
        }
        assertEquals(422, error.status)
        assertEquals(spokenError, error.spokenError)
        assertRequest("POST", "/mobile/t3/send")
        Unit
    }

    @Test fun configUsesGetAndPartialPost() = runBlocking {
        json(Json.encodeToString(VoiceCommands()))
        assertEquals(VoiceCommands(), gateway.getConfig())
        assertRequest("GET", "/mobile/config")

        val updated = VoiceCommands(triggerClear = "erase", silenceMs = 850, triggerReadAloud = "read the reply")
        json(Json.encodeToString(updated))
        assertEquals(
            updated,
            gateway.patchConfig(VoiceCommandsPatch(triggerClear = "erase", silenceMs = 850, triggerReadAloud = "read the reply")),
        )
        val patch = Json.parseToJsonElement(assertRequest("POST", "/mobile/config").body.readUtf8()).jsonObject
        assertEquals(setOf("triggerClear", "silenceMs", "triggerReadAloud"), patch.keys)
        assertEquals("erase", patch.getValue("triggerClear").jsonPrimitive.content)
        assertEquals("read the reply", patch.getValue("triggerReadAloud").jsonPrimitive.content)
    }

    @Test fun readAloudSyncsLearnedAliases() = runBlocking {
        val aliases = listOf("say the reply")
        val config = VoiceCommands(triggerReadAloud = "read the reply", aliasesReadAloud = aliases)
        json(Json.encodeToString(config))
        assertEquals(config, gateway.getConfig())
        assertRequest("GET", "/mobile/config")

        val cleared = config.copy(aliasesReadAloud = emptyList())
        json(Json.encodeToString(cleared))
        assertEquals(cleared, gateway.patchConfig(VoiceCommandsPatch.aliases(SpokenCommand.READ_ALOUD, emptyList())))
        val patch = assertRequest("POST", "/mobile/config").body.readUtf8()
        assertEquals(Json.parseToJsonElement("""{"aliasesReadAloud":[]}"""), Json.parseToJsonElement(patch))
    }

    @Test fun readAloudUsesLockedThreadAndLatestSummaryDuringActiveRun() = runBlocking {
        json("""{"threadId":"locked","thread":{"status":"running","activeRunId":"r-2"},"latestSummary":"Latest reply","spokenSummary":"Old reply"}""")
        assertEquals("Latest reply", gateway.latestThreadSummary("locked"))
        assertEquals("locked", assertRequest("GET", "/mobile/t3/thread").requestUrl?.queryParameter("id"))
    }

    @Test fun readAloudUsesLatestThreadAndFallsBackToOldGatewaySummary() = runBlocking {
        json("""[{"id":"latest","title":"Latest","status":"completed"},{"id":"older","title":"Older","status":"completed"}]""")
        json("""{"threadId":"latest","thread":{"status":"completed"},"spokenSummary":"Summary"}""")
        assertEquals("Summary", gateway.latestThreadSummary(null))
        assertRequest("GET", "/mobile/t3/threads")
        assertEquals("latest", assertRequest("GET", "/mobile/t3/thread").requestUrl?.queryParameter("id"))
    }

    @Test fun t3OfflineLeavesSpeechAndAliasRequestsAvailable() = runBlocking {
        json("""{"appVersion":"0.2.0","ok":true,"whisperReachable":true,"neuralTtsReachable":true,"t3Available":false}""")
        val health = gateway.health()
        assertTrue(health.ok)
        assertFalse(health.t3Available)
        assertEquals("0.2.0", health.appVersion)
        assertRequest("GET", "/mobile/health")

        val wav = "RIFF0000WAVE".encodeToByteArray()
        for (phrase in listOf("grow old, mate", "dictation still works")) {
            json("""{"text":"$phrase"}""")
            assertEquals(phrase, gateway.transcribe(wav, "go on, mate.", bargeIn = false))
            val stt = assertRequest("POST", "/mobile/stt")
            assertEquals("false", stt.requestUrl?.queryParameter("barge_in"))
            assertArrayEquals(wav, stt.body.readByteArray())
        }

        val aliases = listOf("grow old, mate")
        json("""{"aliasesSend":["grow old, mate"],"aliasesUnmute":["resume"]}""")
        val config = gateway.getConfig()
        assertEquals(aliases, config.aliasesSend)
        assertEquals(listOf("resume"), config.aliasesUnmute)
        assertRequest("GET", "/mobile/config")

        for (sendAliases in listOf(aliases, emptyList())) {
            json(Json.encodeToString(config.copy(aliasesSend = sendAliases)))
            val saved = gateway.patchConfig(VoiceCommandsPatch.aliases(SpokenCommand.SEND, sendAliases))
            assertEquals(sendAliases, saved.aliasesSend)
            assertEquals(config.aliasesUnmute, saved.aliasesUnmute)
            val body = assertRequest("POST", "/mobile/config").body.readUtf8()
            val expected = Json.encodeToString(mapOf("aliasesSend" to sendAliases))
            assertEquals(Json.parseToJsonElement(expected), Json.parseToJsonElement(body))
        }

        server.enqueue(MockResponse().setHeader("Content-Type", "audio/wav").setBody(Buffer().write(wav)))
        assertArrayEquals(wav, gateway.synthesize("Test voice", "aiden", "en-us", "conversational", 1f))
        assertRequest("POST", "/mobile/tts")
        Unit
    }

    @Test fun gatewayErrorsSurfaceSafeMessageAndStatus() = runBlocking {
        server.enqueue(MockResponse().setResponseCode(401).setBody("""{"error":"Bearer token required"}"""))
        val error = try {
            gateway.health()
            throw AssertionError("Expected a gateway error")
        } catch (error: GatewayException) {
            error
        }
        assertEquals(401, error.status)
        assertEquals("Bearer token required", error.message)
        assertRequest("GET", "/mobile/health")
        Unit
    }

    private fun json(body: String) {
        server.enqueue(MockResponse().setHeader("Content-Type", "application/json").setBody(body))
    }

    private fun assertRequest(method: String, path: String) = server.takeRequest().also {
        assertEquals(method, it.method)
        assertEquals(path, it.requestUrl?.encodedPath)
        assertEquals("Bearer voice-test", it.getHeader("Authorization"))
    }
}
