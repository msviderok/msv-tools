package dev.t3voice.app.state

import dev.t3voice.app.network.T3Thread

enum class ListeningState(val label: String) {
    STOPPED("Stopped"),
    LISTENING("Listening"),
    MUTED("Standby"),
}

data class VoiceState(
    val listening: ListeningState = ListeningState.STOPPED,
    val statusMessage: String = "Ready when you are",
    val inputLevel: Float = 0f,
    val transcriptBuffer: String = "",
    val threads: List<T3Thread> = emptyList(),
    val lockedThreadId: String? = null,
    val isSpeaking: Boolean = false,
    val speechPending: Boolean = false,
    val lastSpokenSummary: String? = null,
    val eventLog: List<String> = emptyList(),
    val gatewayReachable: Boolean = false,
    val whisperReachable: Boolean = false,
    val neuralTtsReachable: Boolean = false,
    val t3Available: Boolean = false,
    val sending: Boolean = false,
    val error: String? = null,
    val learningCommand: String? = null,
    val recordingLearning: Boolean = false,
    val lastLearnedCommand: String? = null,
    val lastLearnedFeedback: String? = null,
)
