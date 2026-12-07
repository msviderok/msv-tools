package dev.t3voice.app.service

import dev.t3voice.app.network.MobileThreadDetail
import dev.t3voice.app.network.ThreadMessage
import uniffi.voice_android_ffi.ReadAloudMode

/** Tracks independently addressed threads without replaying their existing completion on selection. */
internal class RunProgress {
    data class Pending(
        val runId: String?,
        val baseline: MobileThreadDetail?,
        val mode: ReadAloudMode,
    )

    data class Completion(val summary: String, val mode: ReadAloudMode)

    private data class Reply(val runId: String?, val message: ThreadMessage?, val summary: String)
    private var previous: MobileThreadDetail? = null
    private var announced: Reply? = null
    private val pending = ArrayDeque<Pending>()
    val hasPending get() = pending.isNotEmpty()
    val baseline get() = previous

    fun expect(send: Pending) {
        pending.addLast(send)
    }

    fun observe(detail: MobileThreadDetail): Completion? {
        val before = previous
        previous = detail
        val summary = detail.spokenSummary ?: return null
        val reply = Reply(detail.thread.latestRunId, detail.latestAssistantMessage, summary)
        if (reply == announced) return null

        val queued = pending.firstOrNull()
        val baseline = queued?.baseline
        val knownRun = pending.indexOfFirst { it.runId != null && it.runId == reply.runId }
        val matchesQueue = queued?.runId == null && queued != null && (
            baseline != null && (reply.runId != baseline.thread.latestRunId ||
                (baseline.spokenSummary == null && baseline.thread.activeRunId == null) ||
                (reply.runId == null && baseline.latestAssistantMessage != reply.message)) ||
                baseline == null && before != null && changed(before, detail)
            )
        val mode = when {
            knownRun >= 0 -> {
                repeat(knownRun) { pending.removeFirst() }
                pending.removeFirst().mode
            }
            matchesQueue -> pending.removeFirst().mode
            before != null && changed(before, detail) -> ReadAloudMode.DEFAULT
            else -> return null
        }
        announced = reply
        return Completion(summary, mode)
    }

    private fun changed(before: MobileThreadDetail, after: MobileThreadDetail): Boolean =
        before.spokenSummary == null || before.thread.latestRunId != after.thread.latestRunId ||
            before.latestAssistantMessage != after.latestAssistantMessage
}
