package dev.t3voice.app

import dev.t3voice.app.network.MobileThreadDetail
import dev.t3voice.app.network.ThreadMessage
import dev.t3voice.app.network.ThreadStatus
import dev.t3voice.app.service.RunProgress
import org.junit.Assert.*
import org.junit.Test
import uniffi.voice_android_ffi.ReadAloudMode

class RunProgressTest {
    @Test fun selectionDoesNotReplayOldRunAndCompletionIsDeduplicated() {
        val progress = RunProgress()
        assertNull(progress.observe(detail("first")))
        assertNull(progress.observe(detail("first")))
        assertNull(progress.observe(detail("second", running = true)))
        val finished = detail("second")
        assertEquals("Summary second", progress.observe(finished)?.summary)
        assertNull(progress.observe(finished))
    }

    @Test fun explicitRunCanCompleteBeforeFirstPoll() {
        val progress = RunProgress()
        progress.expect(RunProgress.Pending("fast", null, ReadAloudMode.SKIP))
        assertEquals(RunProgress.Completion("Summary fast", ReadAloudMode.SKIP), progress.observe(detail("fast")))
        assertFalse(progress.hasPending)
    }

    @Test fun queuedModeWaitsForNewRunAfterAlreadyActiveRun() {
        val progress = RunProgress()
        val active = detail("old", running = true)
        progress.observe(active)
        progress.expect(RunProgress.Pending(null, active, ReadAloudMode.SKIP))
        assertEquals(ReadAloudMode.DEFAULT, progress.observe(detail("old"))?.mode)
        assertTrue(progress.hasPending)
        assertEquals(ReadAloudMode.SKIP, progress.observe(detail("new"))?.mode)
        assertFalse(progress.hasPending)
    }

    private fun detail(runId: String, running: Boolean = false) = MobileThreadDetail(
        threadId = "thread",
        thread = ThreadStatus("Title", if (running) "running" else "completed", runId, runId.takeIf { running }),
        latestAssistantMessage = if (running) null else ThreadMessage("assistant", runId, "Reply $runId"),
        spokenSummary = if (running) null else "Summary $runId",
    )
}
