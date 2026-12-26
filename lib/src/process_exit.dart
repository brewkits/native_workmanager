import 'package:flutter/foundation.dart';

/// One recent end of this app's process, as Android recorded it.
///
/// Obtained from `NativeWorkManager.recentProcessExits()`. Android 11+ only;
/// the list is empty on iOS and on older Android.
///
/// Why it matters for background work: a `DartWorker` runs a Flutter engine in
/// the app process, and when the OS kills that process the task simply never
/// reports back. Android 17 adds a per-app memory limiter that kills an app
/// over its RAM budget; [isMemoryLimiter] tells you when that was the cause.
@immutable
class ProcessExitInfo {
  /// Creates a record. Normally built by [ProcessExitInfo.fromMap].
  const ProcessExitInfo({
    required this.timestamp,
    required this.reasonCode,
    required this.reason,
    this.description,
    this.importance,
    this.pssKb,
    this.rssKb,
    this.processName,
    this.isMemoryLimiter = false,
  });

  /// Reads the map the Android plugin sends.
  factory ProcessExitInfo.fromMap(Map<String, dynamic> map) => ProcessExitInfo(
        timestamp: DateTime.fromMillisecondsSinceEpoch(
            (map['timestampMs'] as num?)?.toInt() ?? 0),
        reasonCode: (map['reasonCode'] as num?)?.toInt() ?? 0,
        reason: map['reason'] as String? ?? 'unknown',
        description: map['description'] as String?,
        importance: (map['importance'] as num?)?.toInt(),
        pssKb: (map['pssKb'] as num?)?.toInt(),
        rssKb: (map['rssKb'] as num?)?.toInt(),
        processName: map['processName'] as String?,
        isMemoryLimiter: map['isMemoryLimiter'] as bool? ?? false,
      );

  /// When the process ended.
  final DateTime timestamp;

  /// `ApplicationExitInfo.getReason()`, as Android reports it.
  final int reasonCode;

  /// [reasonCode] as a name: `lowMemory`, `crash`, `anr`, `userStopped`,
  /// `memoryLimiter`, `other` and so on, or `unknown` for a code this version
  /// of the plugin does not know. A string rather than an enum, so a new
  /// Android reason does not need a plugin release to be reported.
  final String reason;

  /// Android's free-text description, if any.
  final String? description;

  /// Process importance at the time (`ActivityManager.RunningAppProcessInfo`).
  final int? importance;

  /// Proportional set size in kB when the process ended, if recorded.
  final int? pssKb;

  /// Resident set size in kB when the process ended, if recorded.
  final int? rssKb;

  /// Name of the process that ended.
  final String? processName;

  /// `true` when Android 17's memory limiter ended the process: reason
  /// `memoryLimiter` (Android 17 QPR2 and later), or `other` with
  /// "MemoryLimiter" in the description (17.0 and 17.1).
  final bool isMemoryLimiter;

  /// `true` for the reasons that mean the OS reclaimed memory: [isMemoryLimiter]
  /// or `lowMemory`.
  bool get isMemoryKill => isMemoryLimiter || reason == 'lowMemory';

  @override
  String toString() =>
      'ProcessExitInfo($reason${isMemoryLimiter ? ', memoryLimiter' : ''}, '
      '$timestamp, rssKb: $rssKb${description != null ? ', $description' : ''})';
}
