package dev.brewkits.native_workmanager.concurrency

import dev.brewkits.kmpworkmanager.background.domain.WorkerResult
import dev.brewkits.native_workmanager.NativeLogger
import org.json.JSONObject

/**
 * Per-task deadline (1.12.0): a task that has not started by its deadline is skipped, so a run
 * the OS deferred for hours cannot act on stale data.
 *
 * The deadline rides in the worker's input JSON as [KEY], next to `__taskId`, because that
 * input is the one thing every execution path hands to the worker (direct WorkManager enqueue,
 * resume, retries). [ConcurrencyLimitedWorker] checks it before it takes a permit and again
 * once it has one, since waiting for a `maxConcurrentTasks` slot can outlast the deadline.
 *
 * A skip is a [WorkerResult.Failure] without retry, so Dart receives a failed event whose
 * message starts with `TaskEvent.deadlineExceededMessage` ("Deadline exceeded"). It is not
 * kmpworkmanager's `KEY_DEADLINE_MS` guard: that one returns `Result.success()`, which this
 * plugin would report as a successful run.
 */
internal object DeadlineGuard {
    const val KEY = "__deadlineMs"

    private const val TASK_KEY = "__deadlineTaskId"

    /**
     * Skip messages by taskId. kmpworkmanager's completion event names the worker class, not the
     * task, so the plugin reports this failure from WorkInfo, which carries no message.
     */
    private val skipped = java.util.concurrent.ConcurrentHashMap<String, String>()

    fun takeSkipMessage(taskId: String): String? = skipped.remove(taskId)

    /** Must match `TaskEvent.deadlineExceededMessage` on the Dart side. */
    const val MESSAGE_PREFIX = "Deadline exceeded"

    /**
     * Returns [inputJson] with the deadline added. A null input becomes `{"__deadlineMs": …}`.
     * Input that is not a JSON object cannot carry the key, so the deadline is dropped with a
     * warning rather than corrupting the worker's input.
     */
    fun inject(inputJson: String?, deadlineMs: Long, taskId: String? = null): String? {
        val json = try {
            if (inputJson.isNullOrBlank()) JSONObject() else JSONObject(inputJson)
        } catch (e: Exception) {
            NativeLogger.w("deadline ignored: worker input is not a JSON object (${e.message})")
            return inputJson
        }
        json.put(KEY, deadlineMs)
        if (taskId != null) json.put(TASK_KEY, taskId)
        return json.toString()
    }

    fun deadlineOf(input: String?): Long? {
        if (input.isNullOrBlank() || !input.contains(KEY)) return null
        return try {
            JSONObject(input).optLong(KEY, -1L).takeIf { it > 0L }
        } catch (_: Exception) {
            null
        }
    }

    /** A failure result when [input]'s deadline has passed, `null` when the task may run. */
    fun check(input: String?, nowMs: Long = System.currentTimeMillis()): WorkerResult? {
        val deadline = deadlineOf(input) ?: return null
        if (nowMs <= deadline) return null
        val lateMs = nowMs - deadline
        val message = "$MESSAGE_PREFIX by ${lateMs}ms — task skipped"
        NativeLogger.w(message)
        val taskId = runCatching { JSONObject(input!!).optString(TASK_KEY) }.getOrNull()
        if (!taskId.isNullOrEmpty()) skipped[taskId] = message
        return WorkerResult.Failure(
            message = message,
            shouldRetry = false
        )
    }
}
