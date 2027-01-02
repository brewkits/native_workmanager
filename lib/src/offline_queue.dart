import 'package:flutter/foundation.dart';

import 'dart:async';
import 'dart:math' as math;

import 'constraints.dart';
import 'events.dart';
import 'native_work_manager.dart';
import 'platform_interface.dart';
import 'task_trigger.dart';
import 'worker.dart';

/// Retry policy for [OfflineQueue] tasks.
///
/// Determines how many times a task is retried and what constraints
/// must be met before each retry attempt.
@immutable
class OfflineRetryPolicy {
  const OfflineRetryPolicy({
    this.maxRetries = 5,
    this.requiresNetwork = true,
    this.requiresCharging = false,
    this.backoffMultiplier = 2.0,
    this.initialDelay = const Duration(seconds: 30),
    this.maxDelay = const Duration(hours: 6),
  })  : assert(maxRetries >= 0 && maxRetries <= 100,
            'maxRetries must be between 0 and 100'),
        // NaN fails >= 1.0 already; Infinity is clamped to maxDelay in delayFor().
        assert(backoffMultiplier >= 1.0,
            'backoffMultiplier must be >= 1.0 (NaN and negative values not allowed)');

  /// Maximum retry attempts (0–100). Set to 0 for no retries.
  final int maxRetries;

  /// Require any network connection before retrying.
  final bool requiresNetwork;

  /// Require charging before retrying (useful for heavy tasks).
  final bool requiresCharging;

  /// Exponential backoff multiplier (finite number ≥ 1.0; 1.0 = constant interval).
  final double backoffMultiplier;

  /// Delay before the first retry.
  final Duration initialDelay;

  /// Maximum delay cap for exponential backoff.
  final Duration maxDelay;

  /// Convenience: retry up to 10 times on any network.
  static const networkAvailable = OfflineRetryPolicy(
    maxRetries: 10,
    requiresNetwork: true,
  );

  /// Convenience: retry up to 5 times, network required.
  static const networkRequired = OfflineRetryPolicy(
    maxRetries: 5,
    requiresNetwork: true,
  );

  /// Convenience: immediate retry, no constraints.
  static const aggressive = OfflineRetryPolicy(
    maxRetries: 3,
    requiresNetwork: false,
    initialDelay: Duration(seconds: 5),
  );

  /// Compute the delay before retry attempt [attempt] (0-indexed).
  Duration delayFor(int attempt) {
    final ms = initialDelay.inMilliseconds *
        (backoffMultiplier == 1.0
            ? 1.0
            : _pow(backoffMultiplier, attempt.toDouble()));
    final clamped = ms.isFinite
        ? ms.round().clamp(0, maxDelay.inMilliseconds)
        : maxDelay.inMilliseconds;
    return Duration(milliseconds: clamped);
  }

  static double _pow(double base, double exp) {
    return math.pow(base, exp).toDouble();
  }

  /// Convert to map for platform channel.
  Map<String, dynamic> toMap() {
    return {
      'maxRetries': maxRetries,
      'requiresNetwork': requiresNetwork,
      'requiresCharging': requiresCharging,
      'backoffMultiplier': backoffMultiplier,
      'initialDelayMs': initialDelay.inMilliseconds,
      'maxDelayMs': maxDelay.inMilliseconds,
    };
  }
}

/// An entry in an [OfflineQueue].
@immutable
class QueueEntry {
  const QueueEntry({
    required this.taskId,
    required this.worker,
    this.retryPolicy = const OfflineRetryPolicy(),
    this.tag,
  });

  /// Unique ID for this queued task.
  final String taskId;

  /// Worker to execute.
  final Worker worker;

  /// Retry policy for this entry.
  final OfflineRetryPolicy retryPolicy;

  /// Optional tag for grouping / cancellation.
  final String? tag;

  /// Convert to map for platform channel.
  Map<String, dynamic> toMap() {
    return {
      'taskId': taskId,
      'workerClassName': worker.workerClassName,
      'workerConfig': worker.toMap(),
      'retryPolicy': retryPolicy.toMap(),
      'tag': tag,
    };
  }
}

/// An ordered queue of background tasks that are retried automatically.
///
/// The queue itself lives in memory: entries that have not been enqueued yet
/// are lost when the app process ends. The task being run is a normal native
/// task and keeps its own persistence.
///
/// The offline queue is ideal for "best-effort delivery" scenarios:
/// - Uploading analytics events when connectivity is restored
/// - Syncing user data in the background
/// - Sending logs to a remote server
///
/// ## Usage
///
/// ```dart
/// final dir = await getApplicationDocumentsDirectory(); // package:path_provider
/// // Create the queue (one instance per queue in your app)
/// final uploadQueue = OfflineQueue(
///   id: 'upload-queue',
///   maxSize: 100,
///   defaultRetryPolicy: OfflineRetryPolicy.networkAvailable,
/// );
///
/// // Enqueue tasks (safe to call when offline)
/// await uploadQueue.enqueue(QueueEntry(
///   taskId: 'upload-${timestamp}',
///   worker: HttpUploadWorker(
///     url: 'https://api.example.com/events',
///     filePath: '${dir.path}/events.json',
///   ),
/// ));
///
/// // Start processing (call once, e.g. in main())
/// uploadQueue.start();
/// ```
///
/// ## Behavior
///
/// - Tasks run **one at a time** in FIFO order.
/// - Failed tasks are retried with exponential backoff up to
///   [OfflineRetryPolicy.maxRetries] times.
/// - After all retries are exhausted the task is moved to a **dead-letter**
///   state (accessible via [deadLetterCount]).
/// - Calling [enqueue] when the queue is already at [maxSize] **drops the entry
///   silently** — it returns normally without enqueuing and without throwing.
///   Check [pendingCount] against [maxSize] first if you need to know.
///
/// ## Limitations
///
/// The current implementation stores the queue in memory.  If the app is
/// killed, in-flight and pending tasks are re-enqueued from the
/// [NativeWorkManager] task store on the next [start] call (tasks that were
/// accepted by the OS continue to completion natively).
///
/// For a fully persistent queue that survives process death, schedule
/// each task directly with [NativeWorkManager.enqueue] using
/// [Constraints.networkRequired] and the WorkManager retry mechanism
/// (`shouldRetry = true` from the worker result).
class OfflineQueue {
  OfflineQueue({
    required this.id,
    this.maxSize = 100,
    this.defaultRetryPolicy = const OfflineRetryPolicy(),
  });

  /// Unique queue identifier.
  final String id;

  /// Maximum number of pending entries.
  ///
  /// [enqueue] drops the entry silently once this many are pending — it does
  /// not throw. Compare [pendingCount] against this first if you need to know.
  final int maxSize;

  /// Default retry policy for entries that do not specify their own.
  final OfflineRetryPolicy defaultRetryPolicy;

  final List<_QueueSlot> _pending = [];
  final List<_QueueSlot> _deadLetter = [];
  bool _running = false;
  bool _processing = false;

  /// The slot being processed, and the signal [cancel] uses to end its wait.
  _QueueSlot? _current;
  Completer<void>? _interrupt;

  /// How long to wait for a completion event before asking for the task status.
  static const _statusCheckInterval = Duration(hours: 1);

  /// Number of entries currently waiting in the queue.
  int get pendingCount => _pending.length;

  /// Number of entries that exhausted all retries and were dropped.
  int get deadLetterCount => _deadLetter.length;

  /// Whether this queue is currently started (processing tasks as they come).
  bool get isRunning => _running;

  /// Add a [QueueEntry] to the back of the queue.
  ///
  /// If the queue has reached [maxSize] capacity the call returns silently
  /// without enqueuing the entry (the entry is dropped). Safe to call before [start].
  Future<void> enqueue(QueueEntry entry) async {
    if (_pending.length >= maxSize) {
      return;
    }
    _pending.add(_QueueSlot(
      entry: entry,
      policy: entry.retryPolicy,
      attempt: 0,
    ));
    if (_running) _scheduleNext();
  }

  /// Start processing queued tasks.
  ///
  /// Safe to call multiple times — subsequent calls are no-ops.
  void start() {
    if (_running) return;
    _running = true;
    _scheduleNext();
  }

  /// Stop processing.  The current in-flight task (if any) completes normally;
  /// no further tasks are dequeued until [start] is called again.
  void stop() {
    _running = false;
  }

  /// Cancel all queued entries that match [taskId] or [tag].
  void cancel({String? taskId, String? tag}) {
    // Snapshot matching slots and remove from list atomically before issuing
    // native cancels — prevents a concurrent _scheduleNext from dequeuing
    // a slot that is in the process of being cancelled.
    final toCancel = _pending.where((slot) {
      return (taskId != null && slot.entry.taskId == taskId) ||
          (tag != null && slot.entry.tag == tag);
    }).toList();
    _pending.removeWhere((slot) {
      return (taskId != null && slot.entry.taskId == taskId) ||
          (tag != null && slot.entry.tag == tag);
    });
    // Wake the processor if it is waiting on one of the removed entries.
    if (toCancel.any((slot) => identical(slot, _current))) {
      final interrupt = _interrupt;
      if (interrupt != null && !interrupt.isCompleted) interrupt.complete();
    }
    // Fire native cancels after list removal so no further scheduling occurs.
    for (final slot in toCancel) {
      final nativeId = '${id}__${slot.entry.taskId}__${slot.attempt}';
      NativeWorkManager.cancel(taskId: nativeId).ignore();
    }
  }

  /// Remove all dead-letter entries.
  void clearDeadLetter() => _deadLetter.clear();

  // ── Internal ──────────────────────────────────────────────────────────────

  void _scheduleNext() {
    if (!_running || _processing || _pending.isEmpty) return;
    _processing = true;
    _processHead();
  }

  Future<void> _processHead() async {
    if (_pending.isEmpty) {
      _processing = false;
      return;
    }

    final slot = _pending.first;
    final interrupt = Completer<void>();
    _current = slot;
    _interrupt = interrupt;

    // null: the entry was cancelled, or the queue was stopped before it ran.
    bool? succeeded;
    try {
      succeeded = await _runSlot(slot, interrupt.future);
    } catch (_) {
      // enqueue itself failed — treat as task failure
      succeeded = false;
    }
    _current = null;
    _interrupt = null;

    // `cancel()` may have run while we were waiting, so find the slot by
    // identity rather than assuming it is still at the head.
    final index = _pending.indexOf(slot);
    if (index != -1 && succeeded != null) {
      if (succeeded) {
        _pending.removeAt(index);
      } else if (slot.attempt < slot.policy.maxRetries) {
        _pending[index] = _QueueSlot(
          entry: slot.entry,
          policy: slot.policy,
          attempt: slot.attempt + 1,
        );
      } else {
        // Exhausted retries → dead-letter
        _pending.removeAt(index);
        _deadLetter.add(slot);
      }
    }

    _processing = false;
    _scheduleNext();
  }

  /// Runs one attempt of [slot] and reports whether it succeeded, or null if it
  /// was cancelled or the queue stopped before it was enqueued.
  Future<bool?> _runSlot(_QueueSlot slot, Future<void> interrupted) async {
    final policy = slot.policy;

    // Apply delay for retry attempts
    if (slot.attempt > 0) {
      final delay = policy.delayFor(slot.attempt - 1);
      if (delay > Duration.zero) await _waitFor(delay, interrupted);
    }
    if (!_running || !_pending.contains(slot)) return null;

    final nativeId = '${id}__${slot.entry.taskId}__${slot.attempt}';

    // Listen before enqueueing: a fast task can finish before enqueue returns.
    final completion = Completer<TaskEvent>();
    final subscription = NativeWorkManagerPlatform.instance.events
        .where((e) => e.taskId == nativeId && !e.isStarted)
        .listen((e) {
      if (!completion.isCompleted) completion.complete(e);
    });

    Future<bool> submit() async {
      final handler = await NativeWorkManager.enqueue(
        taskId: nativeId,
        trigger: TaskTrigger.oneTime(),
        worker: slot.entry.worker,
        constraints: Constraints(
          requiresNetwork: policy.requiresNetwork,
          requiresCharging: policy.requiresCharging,
          // The queue owns retries; native retries would multiply them.
          maxRetries: 0,
        ),
      );
      return handler.scheduleResult == ScheduleResult.accepted;
    }

    try {
      if (!await submit()) return false;
      while (true) {
        if (!_pending.contains(slot)) {
          // cancel() ran while we were enqueueing or waiting.
          NativeWorkManager.cancel(taskId: nativeId).ignore();
          return null;
        }
        await _waitFor(
          _statusCheckInterval,
          Future.any<void>([completion.future, interrupted]),
        );
        if (completion.isCompleted) return (await completion.future).success;
        if (!_pending.contains(slot)) continue;

        // No event yet. Waiting for a network for hours is normal for an
        // offline queue, so only give up on the task if it really is gone.
        final TaskStatus? status;
        try {
          status = await NativeWorkManager.getTaskStatus(taskId: nativeId);
        } catch (_) {
          // Unknown is not lost: submitting again would replace a running task.
          continue;
        }
        switch (status) {
          case TaskStatus.completed:
            return true;
          case TaskStatus.failed:
          case TaskStatus.cancelled:
            return false;
          case TaskStatus.pending:
          case TaskStatus.running:
          case TaskStatus.paused:
            break;
          case null:
            // Lost: submit it again under the same id, without using a retry.
            if (!await submit()) return false;
        }
      }
    } finally {
      unawaited(subscription.cancel());
    }
  }

  /// Completes after [duration], or as soon as [until] completes.
  static Future<void> _waitFor(Duration duration, Future<void> until) {
    final done = Completer<void>();
    final timer = Timer(duration, () {
      if (!done.isCompleted) done.complete();
    });
    until.whenComplete(() {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    });
    return done.future;
  }
}

@immutable
class _QueueSlot {
  const _QueueSlot({
    required this.entry,
    required this.policy,
    required this.attempt,
  });

  final QueueEntry entry;
  final OfflineRetryPolicy policy;
  final int attempt;
}
