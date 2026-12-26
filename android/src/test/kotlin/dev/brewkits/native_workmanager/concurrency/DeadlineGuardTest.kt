package dev.brewkits.native_workmanager.concurrency

import dev.brewkits.kmpworkmanager.background.domain.WorkerResult
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 1.12.0 per-task deadline: how it travels in the input JSON and when it skips a run. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class DeadlineGuardTest {

    @Test
    fun inject_addsKeyAndKeepsExistingFields() {
        val out = DeadlineGuard.inject("""{"url":"https://example.com","__taskId":"t1"}""", 1_000L)
        val json = JSONObject(out!!)
        assertEquals(1_000L, json.getLong(DeadlineGuard.KEY))
        assertEquals("https://example.com", json.getString("url"))
        assertEquals("t1", json.getString("__taskId"))
    }

    @Test
    fun inject_nullInputBecomesObject() {
        assertEquals(5L, JSONObject(DeadlineGuard.inject(null, 5L)!!).getLong(DeadlineGuard.KEY))
    }

    @Test
    fun inject_nonObjectInputIsLeftAlone() {
        assertEquals("[1,2]", DeadlineGuard.inject("[1,2]", 5L))
    }

    @Test
    fun check_beforeDeadline_lets_task_run() {
        val input = DeadlineGuard.inject("{}", 10_000L)
        assertNull(DeadlineGuard.check(input, nowMs = 9_999L))
        assertNull(DeadlineGuard.check(input, nowMs = 10_000L))
    }

    @Test
    fun check_afterDeadline_failsWithoutRetry() {
        val input = DeadlineGuard.inject("{}", 10_000L)
        val result = DeadlineGuard.check(input, nowMs = 12_500L)
        assertTrue(result is WorkerResult.Failure)
        result as WorkerResult.Failure
        assertFalse(result.shouldRetry)
        assertTrue(result.message.startsWith(DeadlineGuard.MESSAGE_PREFIX))
        assertTrue(result.message.contains("2500ms"))
    }

    @Test
    fun check_withoutDeadline_isNoOp() {
        assertNull(DeadlineGuard.check("""{"url":"x"}""", nowMs = Long.MAX_VALUE))
        assertNull(DeadlineGuard.check(null, nowMs = Long.MAX_VALUE))
        assertNull(DeadlineGuard.check("not json __deadlineMs", nowMs = Long.MAX_VALUE))
    }
}
