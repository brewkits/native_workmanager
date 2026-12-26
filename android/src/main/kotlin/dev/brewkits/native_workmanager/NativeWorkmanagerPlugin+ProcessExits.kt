package dev.brewkits.native_workmanager

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel.Result

/**
 * Why this app's process ended recently, from `ActivityManager.getHistoricalProcessExitReasons`
 * (Android 11+). 1.12.0.
 *
 * A `DartWorker` runs a Flutter engine inside the app process, so it is the first thing the
 * OS takes down when memory runs short. Android 17 adds a per-app memory limiter that kills an
 * app over its RAM budget: on 37.2 and later the reason is `REASON_MEMORY_LIMITER` (17), on
 * 37.0 and 37.1 it is `REASON_OTHER` with "MemoryLimiter" in the description. Without this a
 * background task killed that way just never reports back, and nothing in Dart says why.
 *
 * Reason codes are written as numbers, not `ApplicationExitInfo.REASON_*` constants, so the
 * plugin compiles against SDKs that do not define the newer ones yet.
 */
private val REASON_NAMES = mapOf(
    0 to "unknown",
    1 to "exitSelf",
    2 to "signaled",
    3 to "lowMemory",
    4 to "crash",
    5 to "crashNative",
    6 to "anr",
    7 to "initializationFailure",
    8 to "permissionChange",
    9 to "excessiveResourceUsage",
    10 to "userRequested",
    11 to "userStopped",
    12 to "dependencyDied",
    13 to "other",
    14 to "freezer",
    15 to "packageStateChange",
    16 to "packageUpdated",
    17 to "memoryLimiter",
)

private const val REASON_OTHER = 13
private const val REASON_MEMORY_LIMITER = 17

internal fun NativeWorkmanagerPlugin.handleRecentProcessExits(call: MethodCall, result: Result) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
        // Android 10 and older keep no exit history an app can read.
        return result.success(emptyList<Map<String, Any?>>())
    }
    val max = (call.argument<Int>("max") ?: 10).coerceIn(1, 50)
    try {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            ?: return result.success(emptyList<Map<String, Any?>>())
        val exits: List<ApplicationExitInfo> =
            am.getHistoricalProcessExitReasons(context.packageName, 0, max)
        result.success(exits.map { info ->
            val description = info.description
            val memoryLimiter = info.reason == REASON_MEMORY_LIMITER ||
                (info.reason == REASON_OTHER && description?.contains("MemoryLimiter") == true)
            mapOf(
                "timestampMs" to info.timestamp,
                "reasonCode" to info.reason,
                "reason" to (REASON_NAMES[info.reason] ?: "unknown"),
                "description" to description,
                "importance" to info.importance,
                "pssKb" to info.pss,
                "rssKb" to info.rss,
                "processName" to info.processName,
                "isMemoryLimiter" to memoryLimiter,
            )
        })
    } catch (e: Exception) {
        // Diagnostics must never take the caller down; an unreadable history is an empty one.
        NativeLogger.w("getHistoricalProcessExitReasons failed: ${e.message}")
        result.success(emptyList<Map<String, Any?>>())
    }
}
