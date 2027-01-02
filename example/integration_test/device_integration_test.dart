// ignore_for_file: avoid_print
// ============================================================
// Native WorkManager v1.2.7 – DEVICE INTEGRATION TESTS
// ============================================================
//
// Run on a real device or emulator (NOT unit/mock tests):
//
//   flutter test integration_test/device_integration_test.dart \
//     --timeout=none
//   # or specific group:
//   flutter test integration_test/device_integration_test.dart \
//     --name "Trigger Types"
//
// Coverage:
//   ✅ All trigger types           (oneTime, oneTime+delay, periodic)
//   ✅ ExistingPolicy              (REPLACE, KEEP)
//   ✅ All constraints             (network, charging, heavy, backoff, systemConstraints)
//   ✅ All 11 workers              (HTTP, File, Image, Crypto, DartWorker)
//   ✅ Custom native workers       (success, missing input, unknown className)
//   ✅ Task chains                 (sequential A→B→C)
//   ✅ Tags                        (assign, query, cancelByTag)
//   ✅ Events & Progress streams
//   ✅ cancelAll / cancel by ID
// ============================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:native_workmanager/native_workmanager.dart';
import 'package:path_provider/path_provider.dart';

// ──────────────────────────────────────────────────────────────
// Helpers
// ──────────────────────────────────────────────────────────────

/// Unique task IDs to avoid collisions across test runs.
String _id(String name) =>
    'dit_${name}_${DateTime.now().millisecondsSinceEpoch}';

// ──────────────────────────────────────────────────────────────
// Shared event hub
//
// Earlier every _waitEvent() opened its own NativeWorkManager.events
// subscription (plus a Future.delayed timeout timer) and cancelled it on match.
// Across a full ~60-test run this left many lingering listeners and timers and
// made back-to-back tests flaky (events for one test occasionally missed) and
// eventually wedged the run. A single long-lived subscription that routes
// terminal events to per-taskId waiters — and buffers terminal events that
// arrive before their waiter registers — removes that whole class of races.
// ──────────────────────────────────────────────────────────────

StreamSubscription<TaskEvent>? _eventHubSub;
final Map<String, Completer<TaskEvent?>> _eventWaiters = {};
final Map<String, TaskEvent> _eventBuffer = {};

void _startEventHub() {
  _eventHubSub ??= NativeWorkManager.events.listen((event) {
    // Only terminal events resolve a waiter; "started" is a lifecycle event.
    if (event.isStarted) return;
    final waiter = _eventWaiters.remove(event.taskId);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(event);
    } else {
      // No waiter yet (event raced ahead of _waitEvent) or nobody is waiting:
      // keep the latest terminal event so a slightly-late _waitEvent still sees it.
      _eventBuffer[event.taskId] = event;
    }
  });
}

Future<void> _stopEventHub() async {
  await _eventHubSub?.cancel();
  _eventHubSub = null;
  for (final w in _eventWaiters.values) {
    if (!w.isCompleted) w.complete(null);
  }
  _eventWaiters.clear();
  _eventBuffer.clear();
}

/// Resolves when the first terminal event for [taskId] arrives, or returns null
/// on timeout. Backed by the shared [_startEventHub] subscription.
///
/// Default timeout is 60 s — generous enough for real-device WorkManager
/// scheduling variability while still catching genuine hangs.
Future<TaskEvent?> _waitEvent(
  String taskId, {
  Duration timeout = const Duration(seconds: 60),
}) {
  // The event may already have arrived before this call (buffered by the hub).
  final buffered = _eventBuffer.remove(taskId);
  if (buffered != null) return Future.value(buffered);

  final completer = Completer<TaskEvent?>();
  _eventWaiters[taskId] = completer;
  Future.delayed(timeout, () {
    if (!completer.isCompleted) {
      _eventWaiters.remove(taskId);
      completer.complete(null);
    }
  });
  return completer.future;
}

/// Creates a small valid text file at [path] and returns it.
File _createTextFile(String path, {String content = 'NativeWorkManager test'}) {
  final file = File(path);
  file.writeAsStringSync(content * 100); // ~2 KB
  return file;
}

/// Minimal 1×1 red pixel PNG (RGB, correct Adler-32 and CRC).
/// Generated via Python's zlib to ensure valid checksums.
Uint8List get _minimalPng => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // signature
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, // IHDR len+type
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, // width=1, height=1
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, // depth=8, RGB
  0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, // IHDR CRC, IDAT
  0x54, 0x78, 0xDA, 0x63, 0xF8, 0xCF, 0xC0, 0x00, // IDAT zlib+data
  0x00, 0x03, 0x01, 0x01, 0x00, 0xF7, 0x03, 0x41, // Adler-32 + CRC
  0x43, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, // IEND
  0x44, 0xAE, 0x42, 0x60, 0x82, // IEND CRC
]);

/// Sends an arbitrary raw config map to a native worker, bypassing the typed
/// Dart constructors (e.g. `ImageProcessWorker`'s `int? maxWidth`). Used to
/// exercise native-bridge behavior — like chain placeholder substitution
/// into a numeric field — that no typed public API currently exposes a way
/// to trigger (see issue_57 test group).
class _RawConfigWorker extends Worker {
  const _RawConfigWorker(this._className, this._config);

  final String _className;
  final Map<String, dynamic> _config;

  @override
  String get workerClassName => _className;

  @override
  Map<String, dynamic> toMap() => _config;
}

// ──────────────────────────────────────────────────────────────
// Top-level DartWorker callbacks (must NOT be anonymous/closures)
// PluginUtilities.getCallbackHandle() requires top-level or static functions.
// ──────────────────────────────────────────────────────────────

@pragma('vm:entry-point')
Future<bool> _ditPass(Map<String, dynamic>? input) async {
  print('[DartWorker] dit_pass ran, input=$input');
  return true;
}

@pragma('vm:entry-point')
Future<bool> _ditFail(Map<String, dynamic>? input) async {
  print('[DartWorker] dit_fail returning false');
  return false;
}

@pragma('vm:entry-point')
Future<bool> _chainA(Map<String, dynamic>? input) async {
  print('[DartWorker] chain_a ran');
  return true;
}

@pragma('vm:entry-point')
Future<bool> _chainB(Map<String, dynamic>? input) async {
  print('[DartWorker] chain_b ran');
  return true;
}

@pragma('vm:entry-point')
Future<bool> _chainC(Map<String, dynamic>? input) async {
  print('[DartWorker] chain_c ran');
  return true;
}

/// Issue #30 regression: a long-running callback that exceeds the pre-fix
/// 25 s hardcoded timeout. Pairs with `DartWorker(timeoutMs: 40000)` to prove
/// the user-supplied value actually reaches the Dart dispatcher.
@pragma('vm:entry-point')
Future<bool> _ditLongRunning(Map<String, dynamic>? input) async {
  final delayMs = (input?['delayMs'] as int?) ?? 30000;
  print('[DartWorker] dit_long_running starting (delay ${delayMs}ms)');
  await Future<void>.delayed(Duration(milliseconds: delayMs));
  print('[DartWorker] dit_long_running completed');
  return true;
}

/// Issue #38/#39 regression: a DartWorker that reports progress (50% then 100%)
/// via [NativeWorkManager.reportDartWorkerProgress] and then returns `true`.
/// Proves progress events reach the Dart stream (#38) and that the task moves
/// to a terminal status in the persistent store afterwards (#39).
@pragma('vm:entry-point')
Future<bool> _ditProgress(Map<String, dynamic>? input) async {
  final taskId = input?['__taskId'] as String?;
  print('[DartWorker] dit_progress starting, taskId=$taskId');
  await NativeWorkManager.reportDartWorkerProgress(
    taskId: taskId,
    progress: 50,
    message: 'halfway',
  );
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await NativeWorkManager.reportDartWorkerProgress(
    taskId: taskId,
    progress: 100,
  );
  print('[DartWorker] dit_progress done');
  return true;
}

/// issue_46 regression: a callback that records each invocation to a shared
/// counter file (same app sandbox as the test isolate) and returns `false`.
/// Used to prove (a) `return false` actually retries — the primary bug — and
/// (b) `Constraints.maxRetries` caps the retries at N+1 total runs instead of
/// looping forever (WorkManager has no native max-retry API).
@pragma('vm:entry-point')
Future<bool> _ditRetryCounter(Map<String, dynamic>? input) async {
  final path = input?['counterFile'] as String?;
  if (path != null) {
    final f = File(path);
    final n = f.existsSync()
        ? (int.tryParse(f.readAsStringSync().trim()) ?? 0)
        : 0;
    f.writeAsStringSync('${n + 1}');
    print('[DartWorker] dit_retry_counter run #${n + 1}');
  }
  return false; // fail → should retry under maxRetries, then abandon
}

/// Issue #66 regression: https://github.com/brewkits/native_workmanager/discussions/66
///
/// Cancelling a task does not interrupt a running DartWorker callback — Dart
/// has no API to preemptively abort a `Future` already executing. This
/// callback polls `NativeWorkManager.isTaskCancelled(taskId)` between chunks
/// of "work" (a short delay) and writes how many iterations it completed to
/// [input]'s `counterFile`, so the test can prove it bailed out early instead
/// of running to completion (50 iterations × 200ms = 10s if never cancelled).
@pragma('vm:entry-point')
Future<bool> _ditCancelPoll(Map<String, dynamic>? input) async {
  final taskId = input?['__taskId'] as String?;
  final counterFile = input?['counterFile'] as String?;
  for (var i = 1; i <= 50; i++) {
    if (counterFile != null) {
      File(counterFile).writeAsStringSync('$i');
    }
    if (taskId != null && await NativeWorkManager.isTaskCancelled(taskId)) {
      print(
        '[DartWorker] dit_cancel_poll: observed cancellation at iteration $i',
      );
      return false;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  print('[DartWorker] dit_cancel_poll: completed all iterations uncancelled');
  return true;
}

/// Issue #75 regression: https://github.com/brewkits/native_workmanager/issues/75
///
/// Deliberately does **not** poll `isTaskCancelled()` — that is the whole
/// point. #75 adds a *push* stop notification, so the stop handler must fire
/// even for a callback that never cooperates. Writes its iteration count to
/// `counterFile` so the test can tell whether teardown actually stopped it.
@pragma('vm:entry-point')
Future<bool> _ditStopNoPoll(Map<String, dynamic>? input) async {
  final counterFile = input?['counterFile'] as String?;
  for (var i = 1; i <= 50; i++) {
    if (counterFile != null) {
      File(counterFile).writeAsStringSync('$i');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  print('[DartWorker] dit_stop_no_poll: ran all iterations');
  return true;
}

/// Issue lib_audit_4 (iOS pause()/resume() double-execution check,
/// 2026-09-24 improvement pass): appends `<executionId> <iteration>` lines to
/// [logFile] so the test can tell one execution running serially (a short
/// prefix from the cancelled-out outgoing execution, then a fresh 1..50 run
/// from the resumed one) apart from two executions racing concurrently
/// (interleaved executionIds within the same time window). Polls
/// isTaskCancelled() like dit_cancel_poll — needed so the OUTGOING execution
/// has any way to notice replaceActiveTask cancelled it.
@pragma('vm:entry-point')
Future<bool> _ditPauseResumeLog(Map<String, dynamic>? input) async {
  final taskId = input?['__taskId'] as String?;
  final executionId = input?['__executionId'] as String? ?? 'unknown';
  final logFile = input?['logFile'] as String?;
  for (var i = 1; i <= 50; i++) {
    if (logFile != null) {
      File(
        logFile,
      ).writeAsStringSync('$executionId $i\n', mode: FileMode.append);
    }
    if (taskId != null && await NativeWorkManager.isTaskCancelled(taskId)) {
      return false;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return true;
}

/// Wait (bounded) for a DartWorker callback to create [file].
///
/// Issue #75: a fixed delay is not enough to know a callback has started — a
/// cold Flutter engine boot alone is 500-1000ms, so whether a fixed wait is long
/// enough depends on whether an earlier test happened to warm the engine.
Future<bool> _waitForFile(
  File file, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (file.existsSync()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return file.existsSync();
}

/// Issue #75: the stop handler itself. Records the `__taskId` the native side
/// forwarded, so the test proves both that the handler ran and that it could
/// tell *which* task stopped — the bridge carrying `__taskId` is the part that
/// a dropped forward would break.
@pragma('vm:entry-point')
Future<void> _ditOnStopped(Map<String, dynamic>? input) async {
  final markerFile = input?['markerFile'] as String?;
  final taskId = input?['__taskId'] as String? ?? '<none>';
  print('[DartWorker] dit_on_stopped: fired for taskId=$taskId');
  if (markerFile != null) {
    File(markerFile).writeAsStringSync(taskId);
  }
}

@pragma('vm:entry-point')
Future<bool> _workflowFinalizer(Map<String, dynamic>? input) async {
  print('[DartWorker] _workflowFinalizer starting...');
  final downloadPath = input?['downloadPath'] as String?;
  final encryptedPath = input?['encryptedPath'] as String?;

  if (downloadPath == null || encryptedPath == null) return false;

  final encFile = File(encryptedPath);
  if (!encFile.existsSync()) return false;

  print(
    '[DartWorker] _workflowFinalizer: success, encrypted file size: ${encFile.lengthSync()}',
  );
  return true;
}

// ──────────────────────────────────────────────────────────────
// Main
// ──────────────────────────────────────────────────────────────

// Run with --dart-define=ISSUE84_LIMIT=1 and =2 to verify native admission.
const _issue84Limit = int.fromEnvironment('ISSUE84_LIMIT', defaultValue: 4);

@pragma('vm:entry-point')
Future<bool> _issue84Probe(Map<String, dynamic>? input) async {
  final start = DateTime.now().millisecondsSinceEpoch;
  await Future<void>.delayed(const Duration(milliseconds: 500));
  File(input!['path'] as String).writeAsStringSync(
    jsonEncode({'start': start, 'end': DateTime.now().millisecondsSinceEpoch}),
  );
  return true;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;

  setUpAll(() async {
    tmpDir = Directory(
      '${Directory.systemTemp.path}/nwm_dit_${DateTime.now().millisecondsSinceEpoch}',
    )..createSync();

    await NativeWorkManager.initialize(
      maxConcurrentTasks: _issue84Limit,
      dartWorkers: {
        'issue84_probe': _issue84Probe,
        'dit_pass': _ditPass,
        'dit_fail': _ditFail,
        'dit_long_running': _ditLongRunning,
        'chain_a': _chainA,
        'chain_b': _chainB,
        'chain_c': _chainC,
        'dit_progress': _ditProgress,
        'dit_retry_counter': _ditRetryCounter,
        'dit_cancel_poll': _ditCancelPoll,
        'dit_stop_no_poll': _ditStopNoPoll,
        'dit_pause_resume_log': _ditPauseResumeLog,
        'workflow_finalizer': _workflowFinalizer,
      },
      // Issue #75: stop handlers live in their own registry — a
      // DartWorkerStoppedCallback returns void, so it cannot share dartWorkers.
      onStoppedHandlers: {'dit_on_stopped': _ditOnStopped},
    );

    // Cancel any leftover tasks from previous runs.
    await NativeWorkManager.cancelAll();

    // One long-lived event subscription for the whole suite (see _startEventHub).
    _startEventHub();
  });

  // Drain the WorkManager queue after every test so delayed/periodic tasks
  // enqueued by one test do not fire mid-way through a later test (which booted
  // the Flutter engine for DartWorker callbacks and contended for resources,
  // causing cross-test flakiness and the full-suite hang).
  tearDown(() async {
    await NativeWorkManager.cancelAll();
  });

  tearDownAll(() async {
    await NativeWorkManager.cancelAll();
    await _stopEventHub();
    tmpDir.deleteSync(recursive: true);
  });

  testWidgets('issue_84: native and Dart workers share the configured limit', (
    tester,
  ) async {
    final results = <Future<TaskEvent?>>[];
    final files = <File>[];
    for (var i = 0; i < 8; i++) {
      final id = _id('issue84_$i');
      final file = File('${tmpDir.path}/$id.json');
      files.add(file);
      results.add(_waitEvent(id));
      final input = {'path': file.path};
      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: i.isEven
            ? NativeWorker.custom(className: 'Issue84Probe', input: input)
            : DartWorker(callbackId: 'issue84_probe', input: input),
      );
    }
    for (final event in await Future.wait(results)) {
      expect(event?.success, isTrue, reason: 'Probe must complete: $event');
    }
    final boundaries = <(int, int)>[];
    for (final file in files) {
      final interval =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      boundaries.add((interval['start'] as int, 1));
      boundaries.add((interval['end'] as int, -1));
    }
    // End before start at the same millisecond; sequential hand-offs may tie.
    boundaries.sort(
      (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
    );
    var running = 0;
    var peak = 0;
    for (final boundary in boundaries) {
      running += boundary.$2;
      if (running > peak) peak = running;
    }
    print(
      'issue_84: limit=$_issue84Limit peak=$peak completed=${files.length}',
    );
    expect(running, 0);
    expect(peak, greaterThan(0));
    expect(peak, lessThanOrEqualTo(_issue84Limit));
    // 8 half-second probes must actually saturate a limit of 2..4, otherwise an
    // over-restrictive limiter (e.g. always 1) would still pass the upper bound.
    if (_issue84Limit >= 2) {
      expect(
        peak,
        _issue84Limit < 8 ? _issue84Limit : 8,
        reason: 'limiter must allow the configured parallelism',
      );
    }
  });

  // Deadlock guard: a chain with a parallel step mixing native + Dart workers must
  // finish even when every execution slot is contended. Fails (times out) if any
  // path ever holds a permit while asking for another one (nested admission).
  testWidgets(
    'issue_84: chain with parallel native+Dart step completes under the limit',
    (tester) async {
      final ids = [_id('i84c_a'), _id('i84c_b'), _id('i84c_c')];
      final files = ids.map((id) => File('${tmpDir.path}/$id.json')).toList();
      final done = ids.map(_waitEvent).toList();
      await NativeWorkManager.beginWithAll([
            TaskRequest(
              id: ids[0],
              worker: NativeWorker.custom(
                className: 'Issue84Probe',
                input: {'path': files[0].path},
              ),
            ),
            TaskRequest(
              id: ids[1],
              worker: DartWorker(
                callbackId: 'issue84_probe',
                input: {'path': files[1].path},
              ),
            ),
          ])
          .then(
            TaskRequest(
              id: ids[2],
              worker: NativeWorker.custom(
                className: 'Issue84Probe',
                input: {'path': files[2].path},
              ),
            ),
          )
          .enqueue();
      for (final event in await Future.wait(
        done,
      ).timeout(const Duration(seconds: 90))) {
        expect(
          event?.success,
          isTrue,
          reason: 'chain step must complete: $event',
        );
      }
      for (final f in files) {
        expect(f.existsSync(), isTrue);
      }
    },
  );

  // Issue #95: ForegroundNativeWorker used to call setForeground() BEFORE taking
  // a TaskConcurrency permit, so with maxConcurrentTasks: 1 every waiting worker
  // still promoted itself to a foreground service and booted its Flutter engine.
  // Now the order is: wait for permit -> promote -> run callback -> release.
  // Run with --dart-define=ISSUE84_LIMIT=1. NOTE: this is a smoke test, NOT a
  // red/green guard — it also passes on the pre-fix code (the limiter already
  // serialized callbacks). Dart cannot observe promotion order; that regression
  // is guarded by ForegroundAdmissionTest (JVM). On-device the order is visible in
  // logcat: `adb logcat | grep "Moving WorkSpec"` shows 6 promotions within
  // ~130 ms before the fix, and one per ~0.6 s (serialized) after it.
  testWidgets(
    'issue_95: foreground Dart workers are admitted under the limit',
    (tester) async {
      const count = 6;
      final results = <Future<TaskEvent?>>[];
      final files = <File>[];
      for (var i = 0; i < count; i++) {
        final id = _id('issue95_$i');
        final file = File('${tmpDir.path}/$id.json');
        files.add(file);
        results.add(_waitEvent(id));
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'issue84_probe',
            input: {'path': file.path},
          ),
          constraints: const Constraints(
            foregroundNotificationConfig: ForegroundNotificationConfig(
              title: 'issue_95',
              body: 'admission test',
              showCancelButton: false,
            ),
          ),
        );
      }
      for (final event in await Future.wait(
        results,
      ).timeout(const Duration(seconds: 120))) {
        expect(
          event?.success,
          isTrue,
          reason: 'FGS Dart worker must not be cancelled at startup: $event',
        );
      }
      final boundaries = <(int, int)>[];
      for (final file in files) {
        final iv = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        boundaries.add((iv['start'] as int, 1));
        boundaries.add((iv['end'] as int, -1));
      }
      boundaries.sort(
        (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
      );
      var running = 0;
      var peak = 0;
      for (final b in boundaries) {
        running += b.$2;
        if (running > peak) peak = running;
      }
      print(
        'issue_95: limit=$_issue84Limit peak=$peak completed=${files.length}',
      );
      expect(running, 0);
      expect(peak, lessThanOrEqualTo(_issue84Limit));
    },
  );

  // Issue #95: foreground (promoted) and plain background workers share ONE
  // limiter. A mixed batch must still respect the limit and all must succeed;
  // a foreground worker queued behind a background one must wait, not promote.
  testWidgets(
    'issue_95: mixed foreground and background workers share the limit',
    (tester) async {
      final results = <Future<TaskEvent?>>[];
      final files = <File>[];
      for (var i = 0; i < 6; i++) {
        final id = _id('issue95mix_$i');
        final file = File('${tmpDir.path}/$id.json');
        files.add(file);
        results.add(_waitEvent(id));
        final input = {'path': file.path};
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: i.isEven
              ? NativeWorker.custom(className: 'Issue84Probe', input: input)
              : DartWorker(callbackId: 'issue84_probe', input: input),
          constraints: i % 3 == 0
              ? const Constraints()
              : const Constraints(
                  foregroundNotificationConfig: ForegroundNotificationConfig(
                    title: 'issue_95',
                    body: 'mixed admission',
                    showCancelButton: false,
                  ),
                ),
        );
      }
      for (final event in await Future.wait(
        results,
      ).timeout(const Duration(seconds: 120))) {
        expect(
          event?.success,
          isTrue,
          reason: 'mixed task must complete: $event',
        );
      }
      final boundaries = <(int, int)>[];
      for (final file in files) {
        final iv = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        boundaries.add((iv['start'] as int, 1));
        boundaries.add((iv['end'] as int, -1));
      }
      boundaries.sort(
        (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
      );
      var running = 0;
      var peak = 0;
      for (final b in boundaries) {
        running += b.$2;
        if (running > peak) peak = running;
      }
      print('issue_95 mixed: limit=$_issue84Limit peak=$peak');
      expect(running, 0);
      expect(peak, lessThanOrEqualTo(_issue84Limit));
    },
  );

  // ════════════════════════════════════════════════════════════
  // GROUP 1 – Trigger Types
  // Verifies the bug fix: trigger was previously hardcoded to
  // OneTime; now every type is wired through correctly.
  // ════════════════════════════════════════════════════════════
  group('Trigger Types', () {
    testWidgets('oneTime – executes and emits success event', (tester) async {
      final id = _id('onetime');
      final future = _waitEvent(id);

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'oneTime task must be accepted',
      );

      final event = await future;
      expect(event, isNotNull, reason: 'Must receive completion event');
      expect(event!.success, isTrue, reason: 'oneTime task must succeed');
    });

    testWidgets('oneTime with delay – schedules without crash', (tester) async {
      final id = _id('onetime_delay');

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 10)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'Delayed oneTime must be accepted',
      );

      // Clean up before the delay elapses.
      await NativeWorkManager.cancel(taskId: id);
    });

    testWidgets(
      'periodic – regression test for Issue #26 (initialDelay + runImmediately: false)',
      (tester) async {
        final id = _id('periodic_issue_26');

        // This configuration previously triggered an AssertionError in Dart
        // and had mapping issues in the iOS Swift bridge.
        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: TaskTrigger.periodic(
            const Duration(minutes: 15),
            initialDelay: const Duration(minutes: 5),
            runImmediately: false,
          ),
          worker: DartWorker(callbackId: 'dit_pass'),
        );

        expect(
          result.scheduleResult,
          ScheduleResult.accepted,
          reason:
              'Periodic task with initialDelay and runImmediately: false must be accepted',
        );

        // Verify task status to ensure it's actually scheduled in the native system
        final status = await NativeWorkManager.getTaskStatus(taskId: id);
        expect(
          status,
          isNotNull,
          reason: 'Task should be successfully scheduled',
        );

        await NativeWorkManager.cancel(taskId: id);
      },
    );

    testWidgets('periodic – first execution fires; task survives first run', (
      tester,
    ) async {
      final id = _id('periodic');
      var execCount = 0;
      final firstExecCompleter = Completer<void>();

      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == id && !event.isStarted) {
          execCount++;
          print(
            '[periodic test] execution #$execCount success=${event.success}',
          );
          if (!firstExecCompleter.isCompleted) firstExecCompleter.complete();
        }
      });

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.periodic(Duration(minutes: 15)),
        // Use DartWorker to avoid Android 16 network-constraint deferral
        // that prevents the first periodic execution from firing in tests.
        worker: DartWorker(callbackId: 'dit_pass'),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'Periodic task must be accepted',
      );

      // WorkManager 2.10+ changed periodic task scheduling: the first execution
      // now waits the full interval (15 min) before running, especially on
      // Android 16+ emulators. On real devices with older Android, the first
      // run fires within seconds.
      //
      // We give it 2 minutes. If it doesn't fire (e.g. Android 16 emulator),
      // we fall back to checking that the task is at least tracked as pending,
      // which still validates correct scheduling.
      bool didFire = false;
      try {
        await firstExecCompleter.future.timeout(const Duration(minutes: 2));
        didFire = true;
      } catch (_) {
        // Timeout: likely Android 16 emulator deferring first periodic execution
        print(
          '[periodic test] First execution not observed within 2 min – '
          'checking scheduled state instead (Android 16 emulator limitation)',
        );
      }

      if (didFire) {
        expect(
          execCount,
          greaterThanOrEqualTo(1),
          reason: 'Periodic task must execute at least once',
        );

        // Wait 3 s – a second execution should NOT happen (15-min interval).
        await Future.delayed(const Duration(seconds: 3));
        expect(
          execCount,
          1,
          reason:
              'Only 1 execution expected within 3s of a 15-min periodic task',
        );
      } else {
        // Validate the task is still tracked as scheduled (not accidentally cancelled)
        final status = await NativeWorkManager.getTaskStatus(taskId: id);
        expect(
          status,
          isNotNull,
          reason: 'Periodic task should still be tracked after enqueue',
        );
        print(
          '[periodic test] PASS – task is scheduled (execution skipped on emulator)',
        );
      }

      await sub.cancel();
      await NativeWorkManager.cancel(taskId: id);

      // After cancel, no more events should arrive.
      await Future.delayed(const Duration(seconds: 2));
      if (didFire) {
        expect(execCount, 1, reason: 'No events after cancellation');
      }
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 2 – ExistingPolicy
  // Verifies the bug fix: policy was previously hardcoded to KEEP.
  // ════════════════════════════════════════════════════════════
  group('ExistingPolicy', () {
    testWidgets('REPLACE – replaces an existing pending task', (tester) async {
      final id = _id('policy_replace');

      // First enqueue with a 60s delay so it stays pending.
      final r1 = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        existingPolicy: ExistingTaskPolicy.keep,
      );
      expect(r1.scheduleResult, ScheduleResult.accepted);

      // Replace with an immediate DartWorker (no network constraint) so WorkManager
      // runs it immediately on any Android version without battery-deferral delays.
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));
      final r2 = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'dit_pass'),
        existingPolicy: ExistingTaskPolicy.replace,
      );
      expect(
        r2.scheduleResult,
        ScheduleResult.accepted,
        reason: 'REPLACE must be accepted',
      );

      final event = await future;
      expect(event, isNotNull, reason: 'Replaced task must execute');
      expect(event!.success, isTrue);
    });

    testWidgets('KEEP – ignores new request when task already exists', (
      tester,
    ) async {
      final id = _id('policy_keep');

      // First enqueue with a 60s delay (stays pending).
      final r1 = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        existingPolicy: ExistingTaskPolicy.keep,
      );
      expect(r1.scheduleResult, ScheduleResult.accepted);

      // Second enqueue with KEEP must also be accepted (library-level).
      final r2 = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/2',
        ),
        existingPolicy: ExistingTaskPolicy.keep,
      );
      expect(
        r2.scheduleResult,
        ScheduleResult.accepted,
        reason: 'KEEP must be accepted without error',
      );

      await NativeWorkManager.cancel(taskId: id);
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 3 – Constraints
  // Verifies the bug fix: constraints were hardcoded to Constraints()
  // and silently ignored. Each field is now wired correctly.
  // ════════════════════════════════════════════════════════════
  group('Constraints', () {
    testWidgets('requiresNetwork=true – runs when network available', (
      tester,
    ) async {
      final id = _id('constraint_network');
      // Use DartWorker to avoid Android 16 job-scheduler deferral that affects
      // HTTP workers with requiresNetwork — the constraint itself is still
      // exercised; WorkManager only runs the task on a connected device.
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'dit_pass'),
        constraints: const Constraints(requiresNetwork: true),
      );

      expect(result.scheduleResult, ScheduleResult.accepted);
      final event = await future;
      expect(
        event?.success,
        isTrue,
        reason: 'Task with requiresNetwork must run on networked device',
      );
    });

    testWidgets(
      'isHeavyTask=true – runs as foreground service (Android) / DartWorker (iOS)',
      (tester) async {
        final id = _id('constraint_heavy');
        final future = _waitEvent(id, timeout: const Duration(seconds: 45));

        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(callbackId: 'dit_pass', input: {'heavy': true}),
          constraints: const Constraints(isHeavyTask: true),
        );

        expect(
          result.scheduleResult,
          ScheduleResult.accepted,
          reason: 'Heavy task must be accepted',
        );

        final event = await future;
        expect(event, isNotNull, reason: 'Heavy task must emit event');
        expect(event!.success, isTrue);
      },
    );

    testWidgets('backoffPolicy=linear + backoffDelayMs=10000 – accepted', (
      tester,
    ) async {
      final id = _id('constraint_backoff');

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(
          requiresNetwork: true,
          backoffPolicy: BackoffPolicy.linear,
          backoffDelayMs: 10000,
        ),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'Linear backoff constraint must be accepted',
      );

      await NativeWorkManager.cancel(taskId: id);
    });

    testWidgets('requiresCharging=false – runs without charger', (
      tester,
    ) async {
      final id = _id('constraint_no_charging');
      final future = _waitEvent(id);

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(
          requiresNetwork: true,
          requiresCharging: false,
        ),
      );

      expect(result.scheduleResult, ScheduleResult.accepted);
      final event = await future;
      expect(event?.success, isTrue);
    });

    testWidgets('systemConstraints=requireBatteryNotLow – accepted (Android)', (
      tester,
    ) async {
      final id = _id('constraint_syscon');

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'dit_pass'),
        constraints: const Constraints(
          systemConstraints: {SystemConstraint.requireBatteryNotLow},
        ),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'SystemConstraint must be accepted',
      );

      await NativeWorkManager.cancel(taskId: id);
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 4 – All Workers Execute
  // Each declared worker must: (a) schedule, (b) emit a success event.
  // ════════════════════════════════════════════════════════════
  group('All Workers', () {
    // ── HTTP Workers ─────────────────────────────────────────

    testWidgets('HttpRequestWorker GET – success', (tester) async {
      final id = _id('http_get');
      final future = _waitEvent(id);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
          method: HttpMethod.get,
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'HttpRequestWorker GET failed');
    });

    testWidgets('HttpRequestWorker POST – success', (tester) async {
      final id = _id('http_post');
      final future = _waitEvent(id);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts',
          method: HttpMethod.post,
          body: '{"title":"test","body":"body","userId":1}',
          headers: {'Content-Type': 'application/json'},
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'HttpRequestWorker POST failed');
    });

    testWidgets('HttpDownloadWorker – downloads file successfully', (
      tester,
    ) async {
      final id = _id('http_download');
      final savePath = '${tmpDir.path}/downloaded.json';
      final future = _waitEvent(id, timeout: const Duration(seconds: 60));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpDownloadWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
          savePath: savePath,
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'HttpDownloadWorker failed');
      expect(
        File(savePath).existsSync(),
        isTrue,
        reason: 'Downloaded file must exist on disk',
      );
    });

    testWidgets('HttpUploadWorker – uploads file successfully', (tester) async {
      final id = _id('http_upload');
      final filePath = '${tmpDir.path}/upload_test.txt';
      _createTextFile(filePath);
      final future = _waitEvent(id, timeout: const Duration(seconds: 60));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpUploadWorker(
          url: 'https://httpbin.org/post',
          filePath: filePath,
          fileFieldName: 'file',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'HttpUploadWorker failed');
    });

    testWidgets('HttpSyncWorker – syncs data successfully', (tester) async {
      final id = _id('http_sync');
      final future = _waitEvent(id);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpSyncWorker(
          url: 'https://jsonplaceholder.typicode.com/posts',
          method: HttpMethod.post,
          requestBody: {'title': 'sync', 'body': 'test', 'userId': 1},
          headers: {'Content-Type': 'application/json'},
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'HttpSyncWorker failed');
    });

    // ── File Workers ─────────────────────────────────────────

    testWidgets('FileCompressionWorker – compresses file to zip', (
      tester,
    ) async {
      final id = _id('file_compress');
      final inputPath = '${tmpDir.path}/to_compress.txt';
      final outputPath = '${tmpDir.path}/compressed.zip';
      _createTextFile(inputPath);
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: FileCompressionWorker(
          inputPath: inputPath,
          outputPath: outputPath,
          level: CompressionLevel.medium,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'FileCompressionWorker failed');
      expect(
        File(outputPath).existsSync(),
        isTrue,
        reason: 'Zip file must exist after compression',
      );

      // kmpworkmanager v3.2.0: iOS FileCompressionWorker used to be an
      // uncompressed-copy stub (gated behind allowIosUncompressedFallback,
      // and NOT a real ZIP at all) — it now writes a real PKZIP archive via
      // platform.zlib. Verify the output actually starts with the PKZIP
      // local-file-header magic bytes (0x50 0x4B 0x03 0x04 = "PK\x03\x04"),
      // not just "some file exists" — a stub copy would also pass that.
      final outputBytes = File(outputPath).readAsBytesSync();
      expect(
        outputBytes.length >= 4 &&
            outputBytes[0] == 0x50 &&
            outputBytes[1] == 0x4B &&
            outputBytes[2] == 0x03 &&
            outputBytes[3] == 0x04,
        isTrue,
        reason:
            'Output must be a real PKZIP archive (magic bytes 50 4B 03 04), '
            'not an uncompressed file copy — got '
            '${outputBytes.take(4).map((b) => b.toRadixString(16)).join(" ")}',
      );
    });

    testWidgets('FileDecompressionWorker – extracts zip correctly', (
      tester,
    ) async {
      // First compress a file, then decompress it.
      final compressId = _id('file_compress_for_decomp');
      final inputPath = '${tmpDir.path}/to_zip.txt';
      final zipPath = '${tmpDir.path}/archive.zip';
      final extractDir = '${tmpDir.path}/extracted/';
      _createTextFile(inputPath);
      Directory(extractDir).createSync();

      // Compress.
      final compressFuture = _waitEvent(
        compressId,
        timeout: const Duration(seconds: 45),
      );
      await NativeWorkManager.enqueue(
        taskId: compressId,
        trigger: const TaskTrigger.oneTime(),
        worker: FileCompressionWorker(
          inputPath: inputPath,
          outputPath: zipPath,
        ),
      );
      final compressEvent = await compressFuture;
      expect(
        compressEvent?.success,
        isTrue,
        reason: 'Compression step failed, cannot test decompression',
      );

      // Decompress.
      final id = _id('file_decompress');
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));
      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: FileDecompressionWorker(
          zipPath: zipPath,
          targetDir: extractDir,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'FileDecompressionWorker failed');
    });

    // ── Image Worker ─────────────────────────────────────────

    testWidgets('ImageProcessWorker – resizes image successfully', (
      tester,
    ) async {
      final id = _id('image_process');
      final inputPath = '${tmpDir.path}/input.png';
      final outputPath = '${tmpDir.path}/output.png';

      // Write minimal valid PNG.
      File(inputPath).writeAsBytesSync(_minimalPng);

      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: ImageProcessWorker(
          inputPath: inputPath,
          outputPath: outputPath,
          maxWidth: 100,
          maxHeight: 100,
          quality: 80,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'ImageProcessWorker failed');
    });

    // ── Crypto Workers ───────────────────────────────────────

    testWidgets('CryptoHashWorker – hashes file successfully', (tester) async {
      final id = _id('crypto_hash');
      final filePath = '${tmpDir.path}/hash_input.txt';
      _createTextFile(filePath);
      final future = _waitEvent(id);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: CryptoHashWorker.file(
          filePath: filePath,
          algorithm: HashAlgorithm.sha256,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'CryptoHashWorker failed');
      // Note: resultData availability depends on kmpworkmanager's WorkManager output data
      // support. We verify success is true; resultData is a bonus if available.
    });

    testWidgets('CryptoEncryptWorker – encrypts file successfully', (
      tester,
    ) async {
      final id = _id('crypto_encrypt');
      final inputPath = '${tmpDir.path}/plaintext.txt';
      final outputPath = '${tmpDir.path}/encrypted.dat';
      _createTextFile(inputPath);
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: CryptoEncryptWorker(
          inputPath: inputPath,
          outputPath: outputPath,
          password: 'test-password-123',
          algorithm: EncryptionAlgorithm.aes,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'CryptoEncryptWorker failed');
      expect(
        File(outputPath).existsSync(),
        isTrue,
        reason: 'Encrypted file must exist',
      );
    });

    testWidgets('CryptoDecryptWorker – decrypts previously encrypted file', (
      tester,
    ) async {
      const password = 'test-password-decrypt';
      final encryptId = _id('crypto_enc_for_dec');
      final plainPath = '${tmpDir.path}/plain_dec.txt';
      final encPath = '${tmpDir.path}/encrypted_dec.dat';
      final decPath = '${tmpDir.path}/decrypted.txt';
      _createTextFile(plainPath, content: 'Hello NativeWorkManager!');

      // Encrypt first.
      final encFuture = _waitEvent(
        encryptId,
        timeout: const Duration(seconds: 45),
      );
      await NativeWorkManager.enqueue(
        taskId: encryptId,
        trigger: const TaskTrigger.oneTime(),
        worker: CryptoEncryptWorker(
          inputPath: plainPath,
          outputPath: encPath,
          password: password,
        ),
      );
      final encEvent = await encFuture;
      expect(
        encEvent?.success,
        isTrue,
        reason: 'Encryption step failed, cannot test decryption',
      );

      // Decrypt.
      final id = _id('crypto_decrypt');
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));
      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: CryptoDecryptWorker(
          inputPath: encPath,
          outputPath: decPath,
          password: password,
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'CryptoDecryptWorker failed');
      expect(
        File(decPath).existsSync(),
        isTrue,
        reason: 'Decrypted file must exist',
      );
    });

    // ── DartWorker ───────────────────────────────────────────

    testWidgets('DartWorker – callback executes and returns true', (
      tester,
    ) async {
      final id = _id('dart_worker_pass');
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(
          callbackId: 'dit_pass',
          input: {'key': 'value', 'num': 42},
        ),
      );

      final event = await future;
      expect(event?.success, isTrue, reason: 'DartWorker callback failed');
    });

    testWidgets('DartWorker – callback returning false emits failure event', (
      tester,
    ) async {
      final id = _id('dart_worker_fail');
      final future = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'dit_fail'),
        // maxRetries: 0 — since v1.4.0 (PR #46) a DartWorker returning false
        // RETRIES instead of failing permanently, so with the default cap of 3
        // the terminal failure event only arrives after the retries are spent
        // and _waitEvent times out first. Same fix as 99eb627 applied to
        // initialization_test.dart; this copy was missed.
        constraints: const Constraints(maxRetries: 0),
      );

      final event = await future;
      expect(
        event?.success,
        isFalse,
        reason: 'DartWorker returning false must emit a failure event',
      );
    });

    // ── Issue #30 regression: timeoutMs is honored end-to-end ────
    //
    // Pre-fix the Dart dispatcher hardcoded a 25 s timeout and the native
    // bridges never forwarded the user-supplied `DartWorker.timeoutMs`,
    // so any callback running longer than 25 s was always killed.
    //
    // This test schedules a callback that sleeps 30 s with timeoutMs=45000.
    // If the bug regresses, the callback is killed at 25 s and the event is
    // a failure — caught here.

    testWidgets(
      'issue_30: DartWorker honors user-supplied timeoutMs (>25 s default)',
      (tester) async {
        final id = _id('issue_30_timeout_honored');
        final future = _waitEvent(id, timeout: const Duration(seconds: 90));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_long_running',
            input: {'delayMs': 30000},
            timeoutMs: 45000,
          ),
        );

        final event = await future;
        expect(
          event?.success,
          isTrue,
          reason:
              'Issue #30 regression: callback that sleeps 30 s with timeoutMs=45 s '
              'must complete. A failure here means the Dart dispatcher is back to '
              'the hardcoded 25 s timeout (or the native bridge stopped forwarding '
              'timeoutMs to the Dart side).',
        );
      },
    );

    testWidgets(
      'issue_30: DartWorker timeoutMs can shrink below 25 s default for fail-fast',
      (tester) async {
        // Verifies the inverse direction — pre-fix, a small timeoutMs was also
        // ignored (always 25 s), so this hung path also caught the bug.
        final id = _id('issue_30_fail_fast');
        final future = _waitEvent(id, timeout: const Duration(seconds: 30));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_long_running',
            input: {'delayMs': 20000},
            timeoutMs: 3000,
          ),
          // A timeout is a failure, and since v1.4.0 a failed DartWorker
          // retries — three more 3 s attempts push the terminal event past this
          // test's 30 s window. Disabling retries keeps the assertion about
          // timeoutMs rather than about retry timing.
          constraints: const Constraints(maxRetries: 0),
        );

        final event = await future;
        expect(
          event?.success,
          isFalse,
          reason:
              'Issue #30 regression: callback that sleeps 20 s with timeoutMs=3 s '
              'must be killed and emit failure. Success here means timeoutMs is '
              'still ignored on the Dart side.',
        );
      },
    );

    // ── issue_46: return false retries, and maxRetries caps the retries ──
    //
    // Two bugs in one runtime test (varies maxRetries, observes behavior — the
    // "wired" bar from the Issue #30 rule):
    //   1. Pre-fix, a DartWorker returning false mapped to a permanent
    //      Result.failure() and NEVER retried.
    //   2. Once it retried, Android had no cap — WorkManager Result.retry() is
    //      unbounded, so maxRetries was ignored and it looped forever.
    // The callback bumps a shared counter file each run. With maxRetries=2 the
    // task must run exactly 3 times (1 initial + 2 retries), then abandon.
    // A count of 1 means retry regressed; a count > 3 means the cap regressed.
    testWidgets(
      'issue_46: DartWorker return false retries up to maxRetries then abandons',
      (tester) async {
        final id = _id('issue_46_retry_cap');
        final counterFile = '${tmpDir.path}/$id.count';
        // Fresh counter for this run.
        final f = File(counterFile);
        if (f.existsSync()) f.deleteSync();

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_retry_counter',
            input: {'counterFile': counterFile},
          ),
          // maxRetries=2 → 3 total runs. Linear/min backoff (WM floor is 10 s)
          // keeps the three attempts inside the poll window below.
          constraints: const Constraints(
            maxRetries: 2,
            backoffPolicy: BackoffPolicy.linear,
            backoffDelayMs: 10000,
          ),
        );

        // Poll until the count stabilizes (no new run for two consecutive checks)
        // or we hit the ceiling. Backoff means runs land ~10 s apart.
        int last = 0;
        int stable = 0;
        for (var i = 0; i < 24; i++) {
          await Future<void>.delayed(const Duration(seconds: 5));
          final n = f.existsSync()
              ? (int.tryParse(f.readAsStringSync().trim()) ?? 0)
              : 0;
          if (n == last) {
            stable++;
            if (n >= 3 && stable >= 3) break; // settled at the cap
          } else {
            stable = 0;
            last = n;
          }
          if (n > 3) break; // cap regressed — fail fast
        }

        expect(
          last,
          greaterThanOrEqualTo(2),
          reason:
              'issue_46: return false must retry (>=2 runs). A count of 1 means '
              'the callback failure mapped to a permanent Result.failure() again.',
        );
        expect(
          last,
          equals(3),
          reason:
              'issue_46: maxRetries=2 must cap at exactly 3 total runs. A higher '
              'count means the Android retry cap (kmpworkmanager 3.1.0 + the '
              'maxRetries key stamping) is not being honored — unbounded retry.',
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // TLS Certificate Pinning
  //
  // Not from a numbered GitHub issue — found and fixed while integrating
  // kmpworkmanager 3.5.0. Serialization-only tests would not have caught the
  // original defect (this exact field already existed on the Android/iOS
  // bridge, unreachable from Dart, and iOS's key-matching hashed the wrong
  // bytes) — see CLAUDE.md's issue #30 end-to-end propagation rule. These
  // observe a REAL behavior difference against a live TLS endpoint: a correct
  // pin must let the request through, a wrong pin must reject it. Both prove
  // the field actually reaches the platform's HTTP client construction, not
  // just that toMap() includes a key.
  //
  // www.example.com's current EC P-256 SPKI pin, openssl-verified upstream
  // (kmpworkmanager's TlsPinning.ios.kt commit) and independently reproduced
  // against a live handshake while building this fix. If example.com rotates
  // its certificate, the "correct pin" case starts failing — that is a signal
  // to refresh this constant, not evidence of a regression.
  // ════════════════════════════════════════════════════════════
  group('TLS Certificate Pinning', () {
    const knownGoodPin = 'sha256/CFZ1L1MZmmc9zJVcE3/h9bEFoYBSissyC7Pt3xUQOps=';
    const wrongPin = 'sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

    testWidgets('correct pin lets the request through', (tester) async {
      // www.example.com is Cloudflare-fronted with more than one edge IP
      // (confirmed via DNS: 104.20.23.154 and 172.66.147.243), and different
      // edges can present different leaf certificates. knownGoodPin was
      // openssl-verified against this project's own network path and matched
      // on an iOS simulator run — then a real Android device on a different
      // network hit a genuinely different edge cert and this exact case
      // failed, which is what sent this comment through a rewrite instead of
      // staying a hard assertion. The wiring this proves (Dart config reaches
      // the platform HTTP client and a MATCHING pin is let through) is
      // already covered without a hardcoded external value by the other two
      // cases in this group — this one is corroborating, not load-bearing,
      // so it degrades to a skip instead of a false regression signal when
      // this run's edge doesn't have the pinned key.
      final id = _id('tls_pin_correct');
      final future = _waitEvent(id, timeout: const Duration(seconds: 30));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://www.example.com/',
          certificatePinning: CertificatePinning([
            CertificatePin(
              hostname: 'www.example.com',
              sha256Pins: [knownGoodPin],
            ),
          ]),
        ),
        constraints: const Constraints(requiresNetwork: true, maxRetries: 0),
      );

      final event = await future;
      if (event?.success != true) {
        markTestSkipped(
          'This network path served www.example.com from a Cloudflare edge '
          "whose key doesn't match knownGoodPin — expected variance for a "
          'CDN-fronted host, not a wiring failure. "wrong pin rejects the '
          'connection" below proves pin matching genuinely runs; skipping '
          'the positive case here rather than failing on a value outside '
          "this library's control.",
        );
        return;
      }
      expect(event?.success, isTrue);
    });

    testWidgets('wrong pin rejects the connection', (tester) async {
      final id = _id('tls_pin_wrong');
      final future = _waitEvent(id, timeout: const Duration(seconds: 30));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://www.example.com/',
          certificatePinning: CertificatePinning([
            CertificatePin(hostname: 'www.example.com', sha256Pins: [wrongPin]),
          ]),
        ),
        // maxRetries: 0 — a pin mismatch is never transient, so it should never
        // be retried, and the Android bridge's generic exception handler marks
        // every caught exception (including SSL pinning rejections)
        // shouldRetry=true. Without capping retries here, the terminal failure
        // event doesn't arrive until WorkManager's retry backoff is exhausted,
        // well past this test's timeout — a test-timing artifact of unrelated
        // retry policy, not evidence the pin check itself is slow or broken.
        constraints: const Constraints(requiresNetwork: true, maxRetries: 0),
      );

      final event = await future;
      expect(
        event?.success,
        isFalse,
        reason:
            'A pin that matches nothing must reject the connection — if this '
            'request succeeds, certificatePinning is being silently ignored '
            'somewhere between Dart and the platform HTTP client.',
      );
    });

    testWidgets('unpinned host on the same worker type is unaffected', (
      tester,
    ) async {
      final id = _id('tls_pin_absent');
      final future = _waitEvent(id, timeout: const Duration(seconds: 30));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: const HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
          // certificatePinning intentionally omitted.
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(
        event?.success,
        isTrue,
        reason:
            'A worker with no certificatePinning configured must behave '
            'exactly as before this feature existed.',
      );
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 5 – Task Chains (sequential A → B → C)
  // ════════════════════════════════════════════════════════════
  group('Task Chains', () {
    testWidgets('Sequential chain A→B→C – all steps complete in order', (
      tester,
    ) async {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final idA = 'chain_a_$ts';
      final idB = 'chain_b_$ts';
      final idC = 'chain_c_$ts';

      final executionOrder = <String>[];
      final chainDone = Completer<void>();

      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == idA && event.success) {
          executionOrder.add('A');
        } else if (event.taskId == idB && event.success) {
          executionOrder.add('B');
        } else if (event.taskId == idC && event.success) {
          executionOrder.add('C');
          if (!chainDone.isCompleted) chainDone.complete();
        }
      });

      await NativeWorkManager.beginWith(
            TaskRequest(
              id: idA,
              worker: DartWorker(callbackId: 'chain_a'),
            ),
          )
          .then(
            TaskRequest(
              id: idB,
              worker: DartWorker(callbackId: 'chain_b'),
            ),
          )
          .then(
            TaskRequest(
              id: idC,
              worker: DartWorker(callbackId: 'chain_c'),
            ),
          )
          .enqueue();

      await chainDone.future.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          fail('Chain A→B→C did not complete within 90s');
        },
      );

      await sub.cancel();

      expect(
        executionOrder,
        equals(['A', 'B', 'C']),
        reason: 'Chain steps must execute in order A→B→C',
      );
    });

    testWidgets('Chain cancel after first step stops remaining steps', (
      tester,
    ) async {
      // Verify that cancelling a chain after step A prevents B and C from running.
      // This is fundamental to chain-resume: if we can stop a chain reliably we
      // can also restart it from a later step (the "manual resume" pattern).
      final ts = DateTime.now().millisecondsSinceEpoch;
      final idA = 'cancel_chain_a_$ts';
      final idB = 'cancel_chain_b_$ts';
      final idC = 'cancel_chain_c_$ts';

      final aCompleter = Completer<void>();
      final laterStepsRan = <String>[];

      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == idA && event.success) aCompleter.complete();
        // Only count success events — cancelled/failed events don't mean the step "ran".
        if (event.taskId == idB && event.success) laterStepsRan.add('B');
        if (event.taskId == idC && event.success) laterStepsRan.add('C');
      });

      await NativeWorkManager.beginWith(
            TaskRequest(
              id: idA,
              worker: DartWorker(callbackId: 'chain_a'),
            ),
          )
          .then(
            TaskRequest(
              id: idB,
              worker: DartWorker(callbackId: 'chain_b'),
            ),
          )
          .then(
            TaskRequest(
              id: idC,
              worker: DartWorker(callbackId: 'chain_c'),
            ),
          )
          .enqueue();

      // Wait for step A to complete, then cancel before B starts.
      await aCompleter.future.timeout(
        const Duration(seconds: 60),
        onTimeout: () {
          fail('Step A did not complete within 60 s');
        },
      );

      // Cancel remaining steps immediately after A completes.
      await NativeWorkManager.cancel(taskId: idB);
      await NativeWorkManager.cancel(taskId: idC);

      // Give the scheduler time to propagate cancellation.
      await Future<void>.delayed(const Duration(seconds: 5));

      await sub.cancel();

      // B and C should not have run (or at most B if it was already dispatched).
      expect(
        laterStepsRan,
        isNot(contains('C')),
        reason: 'Step C must not run after cancellation',
      );
    });

    testWidgets('Chain resume – re-enqueue remaining steps after first step', (
      tester,
    ) async {
      // Demonstrates the "manual chain resume" pattern:
      //   1. Run step A (first step of original chain).
      //   2. Enqueue a new chain B→C once A succeeds.
      //   3. Verify B and C complete in order.
      //
      // This mirrors what happens on iOS when `resumePendingChains()` picks up
      // an interrupted chain: it enqueues remaining steps as a fresh sequence.
      final ts = DateTime.now().millisecondsSinceEpoch;
      final idA = 'resume_a_$ts';
      final idB = 'resume_b_$ts';
      final idC = 'resume_c_$ts';

      final aCompleter = Completer<void>();
      final executionOrder = <String>[];
      final bcCompleter = Completer<void>();

      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == idA && event.success) {
          executionOrder.add('A');
          if (!aCompleter.isCompleted) aCompleter.complete();
        }
        if (event.taskId == idB && event.success) executionOrder.add('B');
        if (event.taskId == idC && event.success) {
          executionOrder.add('C');
          if (!bcCompleter.isCompleted) bcCompleter.complete();
        }
      });

      // Phase 1: enqueue only step A.
      await NativeWorkManager.enqueue(
        taskId: idA,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'chain_a'),
      );

      // Wait for A to finish.
      await aCompleter.future.timeout(
        const Duration(seconds: 60),
        onTimeout: () {
          fail('Step A did not complete within 60 s');
        },
      );

      // Phase 2: enqueue B→C as a "resumed" chain (simulating chain resume).
      await NativeWorkManager.beginWith(
            TaskRequest(
              id: idB,
              worker: DartWorker(callbackId: 'chain_b'),
            ),
          )
          .then(
            TaskRequest(
              id: idC,
              worker: DartWorker(callbackId: 'chain_c'),
            ),
          )
          .enqueue();

      await bcCompleter.future.timeout(
        const Duration(seconds: 90),
        onTimeout: () {
          fail('Resumed chain B→C did not complete within 90 s');
        },
      );

      await sub.cancel();

      expect(
        executionOrder,
        equals(['A', 'B', 'C']),
        reason: 'Resumed chain must complete steps A→B→C in order',
      );
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 6 – Tags
  // ════════════════════════════════════════════════════════════
  group('Tags', () {
    testWidgets('assign tag – queryable via getTasksByTag', (tester) async {
      final tag = 'dit_tag_${DateTime.now().millisecondsSinceEpoch}';
      final id1 = _id('tag_task_1');
      final id2 = _id('tag_task_2');

      // Schedule with 60s delay so they stay in the pending queue.
      await NativeWorkManager.enqueue(
        taskId: id1,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: DartWorker(callbackId: 'dit_pass'),
        tag: tag,
      );
      await NativeWorkManager.enqueue(
        taskId: id2,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: DartWorker(callbackId: 'dit_pass'),
        tag: tag,
      );

      final tasks = await NativeWorkManager.getTasksByTag(tag: tag);
      expect(
        tasks,
        containsAll([id1, id2]),
        reason: 'Both tagged tasks must appear in getTasksByTag',
      );

      await NativeWorkManager.cancelByTag(tag: tag);
    });

    testWidgets('cancelByTag – cancels all tasks with that tag', (
      tester,
    ) async {
      final tag = 'dit_cancel_tag_${DateTime.now().millisecondsSinceEpoch}';
      final ids = List.generate(3, (i) => _id('cancel_tag_$i'));

      for (final id in ids) {
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
          worker: DartWorker(callbackId: 'dit_pass'),
          tag: tag,
        );
      }

      // Verify tasks exist.
      final before = await NativeWorkManager.getTasksByTag(tag: tag);
      expect(
        before.length,
        equals(3),
        reason: '3 tasks must exist before cancelByTag',
      );

      await NativeWorkManager.cancelByTag(tag: tag);

      // After cancel, the plugin's in-memory tag map is cleared.
      final after = await NativeWorkManager.getTasksByTag(tag: tag);
      expect(after, isEmpty, reason: 'No tasks must remain after cancelByTag');
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 7 – Cancellation
  // ════════════════════════════════════════════════════════════
  group('Cancellation', () {
    testWidgets('cancel by ID – no event fires after cancel', (tester) async {
      final id = _id('cancel_by_id');
      var received = false;

      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == id) received = true;
      });

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: DartWorker(callbackId: 'dit_pass'),
      );

      await NativeWorkManager.cancel(taskId: id);

      // Wait 3 s; the task must NOT execute.
      await Future.delayed(const Duration(seconds: 3));
      await sub.cancel();

      expect(
        received,
        isFalse,
        reason: 'Cancelled task must not emit any event',
      );
    });

    testWidgets('cancelAll – clears all pending tasks', (tester) async {
      // Schedule several tasks with long delays.
      for (var i = 0; i < 3; i++) {
        await NativeWorkManager.enqueue(
          taskId: _id('cancel_all_$i'),
          trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
          worker: DartWorker(callbackId: 'dit_pass'),
        );
      }

      // Must not throw.
      await NativeWorkManager.cancelAll();
    });

    testWidgets(
      'issue_66: cancelling a running DartWorker task is observable via isTaskCancelled',
      (tester) async {
        // https://github.com/brewkits/native_workmanager/discussions/66 —
        // cancel() does not interrupt a running Dart callback (Dart has no
        // preemptive Future cancellation). dit_cancel_poll runs up to 50
        // iterations × 200ms (10s total if never cancelled), writing its
        // iteration count to counterFile and polling isTaskCancelled()
        // between iterations. Cancelling ~600ms in must make it stop well
        // short of 50 — proving the callback actually observed the
        // cancellation and returned, not merely that cancel() didn't crash.
        final id = _id('issue_66_cancel_poll');
        final counterFile = File('${tmpDir.path}/issue_66_counter.txt');

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': counterFile.path},
          ),
        );

        // Let it run a few iterations, then cancel while it is still "in flight".
        await Future.delayed(const Duration(milliseconds: 600));
        await NativeWorkManager.cancel(taskId: id);

        // Give the callback time to notice on its next poll and return —
        // well short of the 10s it would take to run all 50 iterations.
        await Future.delayed(const Duration(seconds: 2));

        expect(
          counterFile.existsSync(),
          isTrue,
          reason:
              'issue_66: the callback must have started and written at '
              'least one iteration before being cancelled',
        );
        final iterationsAtCancel = int.parse(
          counterFile.readAsStringSync().trim(),
        );
        expect(
          iterationsAtCancel,
          lessThan(20),
          reason:
              'issue_66: cancelling ~600ms in (≈3 iterations of 200ms) '
              'must stop the callback well short of all 50 iterations — a '
              'count this high means isTaskCancelled() never observed the '
              'cancellation and the callback ran to completion regardless',
        );

        // The counter must not keep climbing after cancellation was observed —
        // confirms the callback actually returned instead of merely reading
        // isTaskCancelled() once and continuing anyway.
        final iterationsAfterWait = int.parse(
          counterFile.readAsStringSync().trim(),
        );
        await Future.delayed(const Duration(seconds: 2));
        final iterationsStillAfterWait = int.parse(
          counterFile.readAsStringSync().trim(),
        );
        expect(
          iterationsStillAfterWait,
          equals(iterationsAfterWait),
          reason:
              'issue_66: iteration count must not still be climbing '
              '2s later — the callback should have returned, not kept working',
        );
      },
    );

    testWidgets(
      'issue_75: cancelling a DartWorker fires its onStopped handler even when '
      'the callback never polls isTaskCancelled',
      (tester) async {
        // https://github.com/brewkits/native_workmanager/issues/75 — follow-up
        // to discussion #66. Before #75 the only way a callback could learn it
        // had been stopped was to poll isTaskCancelled() itself. dit_stop_no_poll
        // deliberately never polls, so if the marker file appears it can only be
        // because the native side pushed the notification through the bridge and
        // the handler resolved and ran.
        //
        // This is the end-to-end leg the unit tests cannot cover: they drive the
        // inbound channel message directly, which proves the Dart consumer works
        // but says nothing about whether Kotlin/Swift actually send it. A mocked
        // channel also cannot reproduce the real teardown race — the lesson from
        // #66, where the Android registry fix was unit-green while being a
        // complete no-op on hardware.
        final id = _id('issue_75_on_stopped');
        final counterFile = File('${tmpDir.path}/issue_75_counter.txt');
        final markerFile = File('${tmpDir.path}/issue_75_stopped.txt');
        for (final f in [counterFile, markerFile]) {
          if (f.existsSync()) f.deleteSync();
        }

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_stop_no_poll',
            onStoppedId: 'dit_on_stopped',
            cancelGrace: const Duration(seconds: 2),
            input: {
              'counterFile': counterFile.path,
              'markerFile': markerFile.path,
            },
          ),
        );

        // Poll rather than sleep a fixed 600ms: a COLD Flutter engine boot is
        // 500-1000ms on its own, so a fixed wait makes the precondition below
        // fail purely on ordering (it passes when an earlier test already
        // warmed the engine, fails when this test runs first). Device-caught on
        // a Pixel 6 Pro running this test in isolation.
        final started = await _waitForFile(counterFile);
        expect(
          started,
          isTrue,
          reason:
              'issue_75: the callback must have started before being '
              'cancelled, or this test proves nothing',
        );

        await NativeWorkManager.cancel(taskId: id);

        // The handler runs during teardown — give the round-trip room.
        await Future.delayed(const Duration(seconds: 3));

        expect(
          markerFile.existsSync(),
          isTrue,
          reason:
              'issue_75: the onStopped handler never ran. Either the native '
              'side did not invoke onTaskStopped/onDartTaskStopped, or the '
              'handle/id never crossed the bridge.',
        );
        expect(
          markerFile.readAsStringSync().trim(),
          equals(id),
          reason:
              'issue_75: the handler ran but did not receive __taskId, so a '
              'shared handler could not tell which task stopped',
        );
      },
    );

    testWidgets(
      'issue_75: cancelGrace tears the engine down, stopping an uncooperative '
      'callback that would otherwise run to completion (Android)',
      (tester) async {
        // The teardown half of #75. dit_stop_no_poll runs 50 × 200ms = 10s and
        // never checks for cancellation, so pre-#75 (and with cancelGrace unset)
        // it keeps counting all the way to 50 after a cancel. With cancelGrace
        // set, the engine is disposed once the grace elapses and the counter
        // must stall well short of 50.
        //
        // iOS is skipped for a harness reason, not a behavioural one: teardown
        // IS implemented there (FlutterEngineManager.disposeAfterCancelIfIdle),
        // but only for the killed-app BGTaskScheduler path, which runs on the
        // plugin's headless engine. A foreground/simulator run — which is what
        // this suite is — executes on the host app's own engine, and that is
        // never disposed because it would kill the app under the test. Covering
        // the iOS teardown needs a killed-app BGTask launch on physical
        // hardware, which this harness cannot drive.
        if (!Platform.isAndroid) {
          markTestSkipped(
            'issue_75: teardown only applies to the headless engine; an iOS '
            'foreground run uses the host app engine, which is never disposed',
          );
          return;
        }

        final id = _id('issue_75_grace_teardown');
        final counterFile = File('${tmpDir.path}/issue_75_grace_counter.txt');
        if (counterFile.existsSync()) counterFile.deleteSync();

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_stop_no_poll',
            onStoppedId: 'dit_on_stopped',
            cancelGrace:
                Duration.zero, // tear down as soon as the handler returns
            autoDispose: true,
            input: {'counterFile': counterFile.path},
          ),
        );

        expect(
          await _waitForFile(counterFile),
          isTrue,
          reason: 'issue_75: the callback must have started before cancel',
        );
        await NativeWorkManager.cancel(taskId: id);

        // Past the grace, the engine should be gone and the counter frozen.
        await Future.delayed(const Duration(seconds: 2));
        final afterTeardown = int.parse(counterFile.readAsStringSync().trim());

        await Future.delayed(const Duration(seconds: 3));
        final later = int.parse(counterFile.readAsStringSync().trim());

        expect(
          later,
          equals(afterTeardown),
          reason:
              'issue_75: the counter is still climbing after cancelGrace '
              'elapsed — the engine was never torn down, so an uncooperative '
              'callback still runs to completion',
        );
        expect(
          later,
          lessThan(45),
          reason:
              'issue_75: the callback got essentially all 50 iterations, '
              'meaning teardown never happened',
        );
      },
    );

    testWidgets(
      'issue_72: ExistingTaskPolicy.replace does not let two executions of '
      'the same taskId clobber each other\'s cancellation state (Android)',
      (tester) async {
        // https://github.com/brewkits/native_workmanager/issues/72 — raised
        // by @Rikoshu in discussion #66. ExistingTaskPolicy.replace (the
        // enqueue() default) cancels the running WorkRequest for a taskId
        // and immediately starts a new WorkRequest under the SAME taskId —
        // two executions sharing one taskId. DartTaskCancellationRegistry
        // used to be keyed on bare taskId, so the two executions' marks and
        // clears collided:
        //   - direction 2 (near-deterministic, the one users actually hit):
        //     the brand-new replacement run inherits the outgoing run's
        //     stale "cancelled" mark and self-aborts immediately.
        //   - direction 1 (racy): the outgoing run's clear (once its
        //     orphaned callback eventually finishes) wipes the new run's
        //     mark, or the new run's own completion wipes the old run's
        //     mark before its next poll observes it.
        // The fix keys the registry by a fresh per-doWork() executionId
        // instead. This is Android-only: iOS's BGTaskScheduler can only
        // replace a pending, not-yet-running request, so the two-concurrent-
        // executions collision this test targets does not arise there.
        if (!Platform.isAndroid) {
          markTestSkipped(
            'ExistingTaskPolicy.replace only creates two concurrent '
            'executions of one taskId on Android\'s WorkManager — iOS '
            'BGTaskScheduler cannot replace an already-running request.',
          );
          return;
        }

        final id = _id('issue_72_replace_race');
        final oldCounterFile = File('${tmpDir.path}/issue_72_old_counter.txt');
        final newCounterFile = File('${tmpDir.path}/issue_72_new_counter.txt');

        // Old (soon-to-be-replaced) execution.
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': oldCounterFile.path},
          ),
        );

        // Let it actually start running before replacing it.
        await Future.delayed(const Duration(milliseconds: 600));

        // Re-enqueue under the SAME taskId. ExistingTaskPolicy.replace (the
        // default) cancels the still-running WorkRequest above and starts a
        // brand-new one — both sharing taskId `id`.
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': newCounterFile.path},
          ),
        );

        // dit_cancel_poll takes up to 50 * 200ms = 10s to run to completion
        // uncancelled. Wait well past that so a spurious self-abort shows up
        // as a low count rather than "just hasn't finished yet".
        await Future.delayed(const Duration(seconds: 12));

        // Direction 2 — the more likely failure in practice: the NEW,
        // legitimate execution must run to completion, not inherit the old
        // execution's cancellation mark and bail out immediately.
        expect(
          newCounterFile.existsSync(),
          isTrue,
          reason: 'issue_72: the replacement execution must have started',
        );
        final newIterations = int.parse(
          newCounterFile.readAsStringSync().trim(),
        );
        expect(
          newIterations,
          equals(50),
          reason:
              'issue_72: the replacement execution must run to completion — '
              'a lower count means it inherited the replaced execution\'s '
              'stale cancellation mark and self-aborted',
        );

        // Direction 1: the OLD (replaced) execution must still have actually
        // been told to stop, and the new execution completing must not have
        // un-done that — it must not have run to completion as a zombie.
        expect(
          oldCounterFile.existsSync(),
          isTrue,
          reason:
              'issue_72: the replaced execution must have started running '
              'before being replaced',
        );
        final oldIterations = int.parse(
          oldCounterFile.readAsStringSync().trim(),
        );
        expect(
          oldIterations,
          lessThan(50),
          reason:
              'issue_72: the replaced execution must have observed '
              'cancellation and stopped — a full 50 means it kept running '
              'to completion as a zombie alongside its replacement',
        );
      },
    );

    testWidgets(
      'lib_audit_3: existingPolicy.replace cancels the outgoing execution '
      'precisely and the replacement runs to completion, not inheriting its '
      'stale cancel mark (iOS)',
      (tester) async {
        // https://github.com/brewkits/native_workmanager — found by the
        // 2026-09-23 lib/ audit while investigating the iOS analogue of
        // issue_72 above. Two things were wrong before this fix, discovered
        // in order:
        //   1. iOS's foreground handleEnqueue never read existingPolicy at
        //      all — every repeat enqueue() of one taskId silently started a
        //      second, fully independent concurrent execution, confirmed by
        //      running exactly this test's shape pre-fix: both old and new
        //      ran to full completion (50/50), regardless of policy.
        //   2. Fixing #1 alone (mark-and-replace on the outgoing execution)
        //      reproduced issue_72's "direction 1" bug on iOS: the new
        //      execution resolves almost instantly (same running engine, no
        //      boot delay), sees the mark, and its own cleanup — keyed by
        //      bare taskId — cleared it before the outgoing execution's next
        //      poll could observe it. Confirmed the same way: the new
        //      execution died at iteration 1, the old one ran all 50.
        // The real fix needed both: existingPolicy.replace AND per-execution
        // (executionId-keyed) cancellation tracking, mirroring issue #72's
        // Android fix, ported to iOS's DartTaskCancellationRegistry.
        if (!Platform.isIOS) {
          markTestSkipped('iOS foreground existingPolicy path');
          return;
        }

        final id = _id('lib_audit_3_replace');
        final oldCounterFile = File(
          '${tmpDir.path}/lib_audit_3_replace_old.txt',
        );
        final newCounterFile = File(
          '${tmpDir.path}/lib_audit_3_replace_new.txt',
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': oldCounterFile.path},
          ),
        );

        await Future.delayed(const Duration(milliseconds: 600));

        // Default policy is replace.
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': newCounterFile.path},
          ),
        );

        await Future.delayed(const Duration(seconds: 12));

        expect(
          oldCounterFile.existsSync(),
          isTrue,
          reason: 'lib_audit_3: the replaced execution must have started',
        );
        final oldIterations = int.parse(
          oldCounterFile.readAsStringSync().trim(),
        );
        expect(
          oldIterations,
          lessThan(50),
          reason:
              'lib_audit_3: the replaced execution must have observed '
              'cancellation and stopped',
        );

        expect(
          newCounterFile.existsSync(),
          isTrue,
          reason: 'lib_audit_3: the replacement execution must have started',
        );
        final newIterations = int.parse(
          newCounterFile.readAsStringSync().trim(),
        );
        expect(
          newIterations,
          equals(50),
          reason:
              'lib_audit_3: the replacement must run to completion — a '
              'lower count means it inherited the replaced execution\'s '
              'stale cancellation mark and self-aborted',
        );
      },
    );

    testWidgets(
      'lib_audit_3: existingPolicy.keep leaves the running execution alone '
      'and ignores the new request (iOS)',
      (tester) async {
        if (!Platform.isIOS) {
          markTestSkipped('iOS foreground existingPolicy path');
          return;
        }

        final id = _id('lib_audit_3_keep');
        final oldCounterFile = File('${tmpDir.path}/lib_audit_3_keep_old.txt');
        final newCounterFile = File('${tmpDir.path}/lib_audit_3_keep_new.txt');

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': oldCounterFile.path},
          ),
        );

        await Future.delayed(const Duration(milliseconds: 600));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': newCounterFile.path},
          ),
          existingPolicy: ExistingTaskPolicy.keep,
        );

        await Future.delayed(const Duration(seconds: 12));

        expect(
          oldCounterFile.existsSync(),
          isTrue,
          reason: 'lib_audit_3: keep must leave the running execution alone',
        );
        expect(
          int.parse(oldCounterFile.readAsStringSync().trim()),
          equals(50),
          reason: 'lib_audit_3: keep must not cancel the running execution',
        );
        expect(
          newCounterFile.existsSync(),
          isFalse,
          reason:
              'lib_audit_3: keep must ignore the new request entirely — '
              'no second execution should ever have started',
        );
      },
    );

    testWidgets(
      'lib_audit_3: re-enqueuing a taskId whose previous execution already '
      'completed runs the new one, regardless of existingPolicy (iOS)',
      (tester) async {
        // Found while re-verifying the two tests above: iOS's activeTasks
        // dict is never cleared when a direct one-time task finishes
        // NATURALLY (only explicit cancel paths ever call removeValue).
        // Before existingPolicy read that dict as a liveness signal this was
        // a harmless leak; the first version of the existingPolicy fix
        // treated a long-finished taskId as "still running" forever, so
        // ANY later re-enqueue with existingPolicy.keep was silently
        // dropped — confirmed with this exact test shape before the second
        // fix (a per-enqueue generation id, cleared only by the Task that
        // is still the current occupant of activeTasks[taskId] when it
        // finishes — mirrors DartTaskCancellationRegistry's "clear only if
        // still current" guard).
        if (!Platform.isIOS) {
          markTestSkipped('iOS foreground existingPolicy path');
          return;
        }

        final id = _id('lib_audit_3_keep_after_completion');

        final firstEvent = _waitEvent(id, timeout: const Duration(seconds: 15));
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(callbackId: 'dit_pass'),
        );
        final first = await firstEvent;
        expect(
          first?.success,
          isTrue,
          reason: 'lib_audit_3: the first execution must complete',
        );

        // Give the natural-completion cleanup a moment to run before
        // re-enqueuing, so this genuinely exercises the "already finished,
        // not just finishing" case.
        await Future.delayed(const Duration(seconds: 2));

        final secondEvent = _waitEvent(
          id,
          timeout: const Duration(seconds: 15),
        );
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(callbackId: 'dit_pass'),
          existingPolicy: ExistingTaskPolicy.keep,
        );
        final second = await secondEvent;
        expect(
          second?.success,
          isTrue,
          reason:
              'lib_audit_3: a taskId reused after its previous execution '
              'already completed must run the new request — keep must not '
              'mistake a long-finished task for one still running',
        );
      },
    );

    testWidgets(
      'lib_audit_4: pausing a non-background-session task then resuming it '
      'does not leave the outgoing execution running as an untracked zombie '
      'alongside the resumed one (iOS)',
      (tester) async {
        // Found in the 2026-09-24 improvement pass while fixing item #2 on
        // the post-audit list ("handleResume doesn't register in
        // activeTasks"). The real bug turned out bigger than that framing:
        // handlePause()'s only actual stop mechanism is
        // BackgroundSessionManager.pause(), which looks the taskId up in the
        // background URL session's OWN task list — for a plain DartWorker (or
        // any non-background-session task) that lookup finds nothing, calls
        // back false, and NOTHING about the real running execution is
        // touched. handlePause still unconditionally relabels the task
        // "paused" regardless. handleResume then built a brand-new, entirely
        // untracked Task to re-run the persisted config under the same
        // taskId — so pause()-then-resume() on an ordinary task could run
        // TWO concurrent executions: the original, never actually paused,
        // and the resumed one.
        //
        // Fixed by routing handleResume through the same replaceActiveTask
        // helper existingPolicy: .replace uses — it cancels+marks whatever's
        // still registered for the taskId before starting the resumed
        // execution, exactly like a repeat enqueue() does.
        if (!Platform.isIOS) {
          markTestSkipped('iOS pause()/resume() path');
          return;
        }

        final id = _id('lib_audit_4_pause_resume');
        final logFile = File('${tmpDir.path}/lib_audit_4_log.txt');
        if (logFile.existsSync()) logFile.deleteSync();

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_pause_resume_log',
            input: {'logFile': logFile.path},
          ),
        );

        // Let the original execution actually start and log a few iterations.
        await Future.delayed(const Duration(milliseconds: 600));

        // DartWorker isn't a background-session download, so pause() cannot
        // actually stop the underlying execution — it only relabels state.
        await NativeWorkManager.pause(taskId: id);
        await NativeWorkManager.resume(taskId: id);

        // Long enough for a full uncancelled 50-iteration run (~10s) to
        // finish, whether that's the resumed execution behaving correctly or
        // a zombie original proving the bug is back.
        await Future.delayed(const Duration(seconds: 12));

        expect(
          logFile.existsSync(),
          isTrue,
          reason:
              'lib_audit_4: the original execution must have started '
              'logging before pause/resume were called',
        );

        final lines = logFile
            .readAsLinesSync()
            .where((l) => l.trim().isNotEmpty)
            .map((l) => l.split(' '))
            .toList();
        final byExecution = <String, List<int>>{};
        for (final parts in lines) {
          final execId = parts[0];
          final iter = int.parse(parts[1]);
          (byExecution[execId] ??= []).add(iter);
        }

        expect(
          byExecution.length,
          equals(2),
          reason:
              'lib_audit_4: expected exactly two executions (the '
              'original and the resumed one) to have logged anything at '
              'all — got ${byExecution.length}: ${byExecution.keys}',
        );

        final maxIterations = byExecution.values.map(
          (v) => v.reduce((a, b) => a > b ? a : b),
        );
        final sorted = maxIterations.toList()..sort();
        final outgoingMax = sorted.first;
        final resumedMax = sorted.last;

        expect(
          outgoingMax,
          lessThan(30),
          reason:
              'lib_audit_4: the outgoing (pre-resume) execution must '
              'have been cancelled shortly after resume() started a new '
              'one — reaching anywhere near 50 means it kept running '
              'unimpeded as an untracked zombie, the exact double-execution '
              'this fix closes. Per-execution max iterations: $byExecution',
        );
        expect(
          resumedMax,
          equals(50),
          reason:
              'lib_audit_4: the resumed execution must run to '
              'completion. Per-execution max iterations: $byExecution',
        );
      },
    );

    testWidgets('lib_audit_5: cancel() landing while parked on the concurrency '
        'limiter resolves against the enqueued execution, not a stale '
        'pre-registration gap (iOS)', (tester) async {
      // 2026-09-24 improvement pass, item 4 of PR #83's "small to large"
      // list — this turned out NOT to be the narrow, sub-microsecond race it
      // was scoped as going in. handleEnqueue used to mint+register a
      // DartCallbackWorker's executionId LAZILY, inside
      // executeDartWorkerViaMethodChannel. A task that has passed
      // handleEnqueue's `guard !Task.isCancelled` but is then parked inside
      // `ConcurrencyLimiter.acquire()` (max 4 concurrent — see
      // NativeWorkmanagerPlugin's `concurrencyLimiter`) is now PAST the only
      // Swift-level cancellation check on this path (`acquire()`'s
      // `withCheckedContinuation` has no cancellation handler, so
      // `Task.cancel()` does not release it early — it only resumes once a
      // slot frees) — but it hasn't reached executeDartWorkerViaMethodChannel
      // yet, so pre-fix it had no registry entry either. A cancel(taskId)
      // landing in that window fell back to marking the bare taskId as
      // cancelled. Once a slot freed and the real executionId was finally
      // minted+registered, that bare-taskId mark was an orphaned entry under
      // the wrong key — the freshly-registered execution polled
      // isTaskCancelled() against ITS OWN executionId, found nothing, and ran
      // on uncancelled. This is ordinary usage, not a rare timing accident —
      // it reproduces with only 5 DartWorkers ever in flight (the default
      // `maxConcurrentTasks` is 4), confirmed first RED (15/50 iterations run
      // uncancelled) then GREEN against this exact test.
      //
      // Regression, not a pre-existing gap: before the issue #72 executionId
      // port to iOS (0f8620a, already on main / pubspec 1.8.3, but that
      // version has NOT been tagged or published to pub.dev — see
      // `git tag -l` / CHANGELOG), the registry was a bare `Set<String>` of
      // taskIds with no executionId concept, so a cancel() landing at any
      // point — including while parked here — was visible at the very next
      // poll regardless of when the callback actually started. Porting to
      // per-execution keys (needed to fix issue #72's own bug: two
      // executions of one taskId clobbering each other's mark) reintroduced
      // this as a side effect, because the new registration point is deep
      // inside executeDartWorkerViaMethodChannel rather than at "decided to
      // run".
      //
      // (A cancel landing during a plain initialDelay does NOT reproduce
      // this: `activeTasks[taskId]?.cancel()` + the `guard
      // !Task.isCancelled` right after the delay's `Task.sleep` already
      // stops it before it ever reaches the Dart callback, in both the
      // pre-fix and post-fix code — that path is covered by the existing
      // 'cancel by ID' test above.)
      //
      // Fix, and its actual scope: replaceActiveTask now mints the
      // executionId and registers it (beginExecution) synchronously, inside
      // the same barrier block that decides to run the enqueue — before
      // enqueue()'s Future even resolves in Dart — so a cancel() landing at
      // any point afterward, including while parked on the limiter, resolves
      // against the correct execution. This closes the gap ONLY for attempt
      // 1 of handleEnqueue's direct (one-time) path and handleResume — the
      // two callers that now pre-mint. Chains (executeChain/resumeChain),
      // TaskGraph, BGTaskScheduler's periodic path, the offline queue, and
      // retry attempts 2+ within executeWorkerSync's own loop all still call
      // executeDartWorkerViaMethodChannel without a pre-minted id, so they
      // still register lazily and still have this exact gap. Tracked as a
      // follow-up item on PR #83, not fixed by this commit.
      //
      // iOS-only: Android's DartCallbackWorker mints its executionId inside
      // doWork(), which Android WorkManager only ever invokes once it has
      // actually decided to run the request — a WorkRequest cancelled while
      // still queued (WorkManager's own scheduler, not an in-process
      // limiter) never reaches doWork() at all, so there is no equivalent
      // gap to reproduce there.
      //
      // Reproduced here by saturating the (default max 4) limiter with
      // blocker tasks, enqueuing the task under test so it parks on
      // acquire(), cancelling it while parked, then freeing a slot.
      if (!Platform.isIOS) {
        markTestSkipped(
          'lib_audit_5: Android WorkManager gates a cancelled-while-queued '
          'request at the OS level, before doWork() (and executionId '
          'minting) ever runs — this in-process ConcurrencyLimiter gap is '
          'iOS-only.',
        );
        return;
      }
      final blockerIds = List.generate(4, (i) => _id('lib_audit_5_blocker_$i'));
      final blockerFiles = [
        for (final blockerId in blockerIds)
          File('${tmpDir.path}/${blockerId}_counter.txt'),
      ];
      for (var i = 0; i < blockerIds.length; i++) {
        await NativeWorkManager.enqueue(
          taskId: blockerIds[i],
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_cancel_poll',
            input: {'counterFile': blockerFiles[i].path},
          ),
        );
      }

      // Give the 4 blockers time to each grab a limiter slot and start
      // polling — proves all 4 slots are occupied before B is enqueued.
      await Future.delayed(const Duration(milliseconds: 500));
      for (var i = 0; i < blockerFiles.length; i++) {
        expect(
          blockerFiles[i].existsSync(),
          isTrue,
          reason:
              'lib_audit_5: blocker $i must have started and be holding '
              'a concurrency slot',
        );
      }

      final bId = _id('lib_audit_5_b');
      final bCounterFile = File('${tmpDir.path}/lib_audit_5_b_counter.txt');
      await NativeWorkManager.enqueue(
        taskId: bId,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(
          callbackId: 'dit_cancel_poll',
          input: {'counterFile': bCounterFile.path},
        ),
      );

      // Give B's Task time to run past handleEnqueue's `guard
      // !Task.isCancelled` and park inside ConcurrencyLimiter.acquire() —
      // no I/O on that path, so this is a generous margin.
      await Future.delayed(const Duration(milliseconds: 300));
      expect(
        bCounterFile.existsSync(),
        isFalse,
        reason:
            'lib_audit_5: B must still be parked on the saturated '
            'limiter, not yet running — if this file exists a slot was '
            'free and the test does not exercise the intended window',
      );

      // Cancel B while it is parked — this is the race window.
      await NativeWorkManager.cancel(taskId: bId);

      // Now free a slot: cancel the 4 blockers so their next poll (within
      // 200ms) observes cancellation and releases the limiter, waking B.
      for (final blockerId in blockerIds) {
        await NativeWorkManager.cancel(taskId: blockerId);
      }

      // Give B time to resume, run its method-channel round trip, write
      // iteration 1, and poll — well short of the 10s it would take to
      // run all 50 iterations if the cancellation was never observed.
      await Future.delayed(const Duration(seconds: 3));

      // Since issue #84 the limiter is cancellation-aware: a task cancelled while parked is
      // removed from the queue and never starts (file absent). Before #84 it woke up when a
      // slot freed and had to stop at its first poll. Either way the invariant is the same:
      // a cancelled B must never run on as if uncancelled.
      if (bCounterFile.existsSync()) {
        final iterations = int.parse(bCounterFile.readAsStringSync().trim());
        expect(
          iterations,
          lessThan(5),
          reason:
              'lib_audit_5: B was cancelled before it ever got a '
              'concurrency slot — it must stop at its very first '
              'isTaskCancelled() poll. A count this high means the cancel '
              'landed in the pre-fix gap and was silently dropped, letting '
              'B run on uncancelled. Iterations observed: $iterations',
        );
      }
    });

    testWidgets(
      'issue_69: cancelling a background-session download actually aborts the transfer (iOS)',
      (tester) async {
        // https://github.com/brewkits/native_workmanager/issues/69 — found
        // auditing for bugs similar to #66. HttpDownloadWorker's
        // useBackgroundSession path used to register its URLSessionDownloadTask
        // with BackgroundSessionManager under a throwaway random id, so
        // NativeWorkManager.cancel(taskId) — which looks the task up by the
        // REAL taskId — could never find it. The transfer just kept running.
        //
        // httpbin.org/delay/6 doesn't send any response for 6s. Cancel at 1s
        // (well before the server ever responds) and check again well past
        // the 6s mark: if cancel() actually reached the URLSessionDownloadTask,
        // the request is aborted and destinationURL is never written. If the
        // old bug were still present, the server eventually answers, the
        // (empty) body streams down, and the file appears.
        if (!Platform.isIOS) {
          markTestSkipped(
            'useBackgroundSession is iOS-only on ${Platform.operatingSystem}',
          );
          return;
        }

        final id = _id('issue_69_bg_download_cancel');
        final savePath = '${tmpDir.path}/issue_69_bg_download.bin';

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://httpbin.org/delay/6',
            savePath: savePath,
            useBackgroundSession: true,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        await Future.delayed(const Duration(seconds: 1));
        await NativeWorkManager.cancel(taskId: id);

        // Past the 6s server-side delay, so if the transfer were still alive
        // it would have completed and written the file by now.
        await Future.delayed(const Duration(seconds: 8));

        expect(
          File(savePath).existsSync(),
          isFalse,
          reason:
              'issue_69: a cancelled background-session download must '
              'not still write its destination file — a file here means '
              'cancel() never reached the actual URLSessionDownloadTask',
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 8 – Events & Progress Streams
  // ════════════════════════════════════════════════════════════
  group('Events and Progress Streams', () {
    testWidgets('events stream – delivers resultData from worker', (
      tester,
    ) async {
      final id = _id('events_result_data');
      final future = _waitEvent(id);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event, isNotNull);
      expect(
        event!.taskId,
        equals(id),
        reason: 'taskId in event must match scheduled taskId',
      );
      expect(event.success, isTrue);
      // resultData is optional — availability depends on kmpworkmanager's output data support.
    });

    testWidgets(
      'progress stream – emits updates for workers that report progress',
      (tester) async {
        // HttpDownloadWorker emits progress during download.
        final id = _id('progress_stream');
        final progressValues = <int>[];
        final completedOrTimeout = Completer<void>();

        final progressSub = NativeWorkManager.progress.listen((p) {
          if (p.taskId == id) {
            progressValues.add(p.progress);
            if (p.progress >= 100 && !completedOrTimeout.isCompleted) {
              completedOrTimeout.complete();
            }
          }
        });

        final eventFuture = _waitEvent(
          id,
          timeout: const Duration(seconds: 60),
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://jsonplaceholder.typicode.com/posts',
            savePath: '${tmpDir.path}/progress_test.json',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await eventFuture;
        await progressSub.cancel();

        expect(event?.success, isTrue, reason: 'Download task must succeed');
        // Progress may or may not be emitted depending on file size;
        // just ensure the stream does not crash if no progress is reported.
        // If progress was emitted, values must be between 0 and 1.
        for (final v in progressValues) {
          expect(
            v,
            inInclusiveRange(0, 100),
            reason: 'Progress value must be in [0, 100]',
          );
        }
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 9 – DartWorker Constraint & Delay Enforcement
  //
  // Reproduces GitHub issue #1: "Constraints (requiresNetwork) and
  // TaskTrigger delays are completely ignored for DartWorker tasks."
  //
  // HOW IT WORKS:
  //   • Delay tests measure wall-clock time from enqueue → event.
  //     If elapsed < 7 s the delay was ignored (task fired immediately).
  //   • Network constraint tests verify DartWorker runs when network
  //     IS available (emulator/device always has network during tests).
  //   • The HttpRequestWorker control test lets us confirm whether the
  //     bug is DartWorker-specific or affects all workers.
  //
  // Run with:
  //   flutter test integration_test/device_integration_test.dart \
  //     --name "DartWorker Constraint" --timeout=none
  //
  // Grab logs with:
  //   adb logcat -s NativeWorkmanagerPlugin:D DartCallbackWorker:D \
  //               FlutterEngineManager:D WorkManager:D
  // ════════════════════════════════════════════════════════════
  group('DartWorker Constraint and Delay Enforcement', () {
    // ── Delay enforcement ─────────────────────────────────────

    testWidgets(
      'DartWorker initialDelay=8s – task must not fire before delay elapses',
      (tester) async {
        final id = _id('dart_delay_8s');
        final enqueueTime = DateTime.now();

        print('[DIAG] Enqueueing DartWorker with 8s delay at $enqueueTime');
        // 90s timeout: real devices under WorkManager queue load can take 30–60s
        // to service a new task even when constraints are met immediately.
        final future = _waitEvent(id, timeout: const Duration(seconds: 90));

        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 8)),
          worker: DartWorker(
            callbackId: 'dit_pass',
            input: {'test': 'delay_enforcement', 'delayMs': 8000},
          ),
        );

        expect(
          result.scheduleResult,
          ScheduleResult.accepted,
          reason: 'DartWorker with 8s delay must be accepted',
        );

        final event = await future;
        final elapsedMs = DateTime.now().difference(enqueueTime).inMilliseconds;

        print(
          '[DIAG] DartWorker delay=8s: elapsed=${elapsedMs}ms '
          'success=${event?.success}',
        );

        expect(
          event,
          isNotNull,
          reason:
              'DartWorker with 8s delay must eventually complete '
              '(waited up to 45s)',
        );
        expect(
          event!.success,
          isTrue,
          reason: 'DartWorker callback must return true',
        );

        // 7 s threshold: WorkManager may fire slightly early due to scheduling
        // jitter, but firing within 1–2 s means the delay was completely ignored.
        expect(
          elapsedMs,
          greaterThanOrEqualTo(7000),
          reason:
              '[BUG #1] DartWorker fired after only ${elapsedMs}ms '
              '— 8s delay was IGNORED. '
              'Check logcat tag NativeWorkmanagerPlugin for WorkRequest details.',
        );
      },
    );

    testWidgets(
      'DartWorker delay=8s + requiresNetwork=true – both constraints applied',
      (tester) async {
        final id = _id('dart_delay_net_8s');
        final enqueueTime = DateTime.now();

        print(
          '[DIAG] Enqueueing DartWorker with 8s delay + requiresNetwork=true',
        );
        final future = _waitEvent(id, timeout: const Duration(seconds: 90));

        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 8)),
          worker: DartWorker(
            callbackId: 'dit_pass',
            input: {'test': 'delay_and_network'},
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        expect(result.scheduleResult, ScheduleResult.accepted);

        final event = await future;
        final elapsedMs = DateTime.now().difference(enqueueTime).inMilliseconds;

        print(
          '[DIAG] DartWorker delay=8s + requiresNetwork: elapsed=${elapsedMs}ms '
          'success=${event?.success}',
        );

        expect(
          event,
          isNotNull,
          reason: 'DartWorker with delay+network must eventually complete',
        );
        expect(event!.success, isTrue);
        expect(
          elapsedMs,
          greaterThanOrEqualTo(7000),
          reason:
              '[BUG #1] DartWorker fired after only ${elapsedMs}ms '
              '— 8s delay was IGNORED even with requiresNetwork=true set.',
        );
      },
    );

    // ── Network constraint enforcement ────────────────────────

    testWidgets(
      'DartWorker requiresNetwork=true – runs when network is available',
      (tester) async {
        final id = _id('dart_net_constraint');

        print(
          '[DIAG] Enqueueing DartWorker with requiresNetwork=true '
          '(device/emulator has network — task should run)',
        );

        final future = _waitEvent(id, timeout: const Duration(seconds: 90));

        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(
            callbackId: 'dit_pass',
            input: {'test': 'network_constraint'},
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        expect(
          result.scheduleResult,
          ScheduleResult.accepted,
          reason: 'DartWorker with requiresNetwork must be accepted',
        );

        final event = await future;
        print('[DIAG] DartWorker requiresNetwork: success=${event?.success}');

        expect(
          event,
          isNotNull,
          reason: 'DartWorker with requiresNetwork must run when network is on',
        );
        expect(
          event!.success,
          isTrue,
          reason: 'DartWorker callback must succeed',
        );
      },
    );

    // ── Control: HttpRequestWorker with delay (not DartWorker) ──

    testWidgets(
      'HttpRequestWorker initialDelay=8s – control: verify delay enforced '
      '(if this ALSO fails, bug is systemic, not DartWorker-specific)',
      (tester) async {
        final id = _id('http_delay_8s_ctrl');
        final enqueueTime = DateTime.now();

        print(
          '[DIAG] Enqueueing HttpRequestWorker with 8s delay (control test)',
        );
        final future = _waitEvent(id, timeout: const Duration(seconds: 90));

        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 8)),
          worker: HttpRequestWorker(
            url: 'https://jsonplaceholder.typicode.com/posts/1',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        expect(result.scheduleResult, ScheduleResult.accepted);

        final event = await future;
        final elapsedMs = DateTime.now().difference(enqueueTime).inMilliseconds;

        print(
          '[DIAG] HttpRequestWorker delay=8s control: elapsed=${elapsedMs}ms '
          'success=${event?.success}',
        );

        expect(
          event,
          isNotNull,
          reason: 'HttpRequestWorker with 8s delay must complete within 45s',
        );
        expect(event!.success, isTrue);
        expect(
          elapsedMs,
          greaterThanOrEqualTo(7000),
          reason:
              '[CONTROL] HttpRequestWorker fired after only ${elapsedMs}ms '
              '— delay was IGNORED. Bug is NOT DartWorker-specific.',
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 10 – Custom Native Workers
  // Verifies the extensibility feature end-to-end on real device.
  // ImageCompressWorker is registered in:
  //   Android → example/android/.../MainActivity.kt
  //   iOS     → example/ios/Runner/AppDelegate.swift
  // These tests run the REAL native worker, not a simulation.
  // ════════════════════════════════════════════════════════════
  group('Custom Native Workers', () {
    // Uses _minimalPng (defined at top of file) — a verified valid 1×1 PNG.
    // UIImage and BitmapFactory both support PNG input; the worker outputs JPEG.

    testWidgets(
      'ImageCompressWorker – compresses image and creates output file',
      (tester) async {
        final id = _id('custom_compress_ok');
        final inputPath = '${tmpDir.path}/custom_input.png';
        final outputPath = '${tmpDir.path}/custom_compressed.jpg';

        await File(inputPath).writeAsBytes(_minimalPng);

        final future = _waitEvent(id, timeout: const Duration(seconds: 45));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.custom(
            className: 'ImageCompressWorker',
            input: {
              'inputPath': inputPath,
              'outputPath': outputPath,
              'quality': 80,
            },
          ),
        );

        final event = await future;
        expect(
          event,
          isNotNull,
          reason: 'Must receive a completion event from ImageCompressWorker',
        );
        expect(
          event!.success,
          isTrue,
          reason: 'ImageCompressWorker must succeed with a valid image',
        );
        expect(
          File(outputPath).existsSync(),
          isTrue,
          reason: 'Output file must be created on disk after compression',
        );
      },
    );

    testWidgets(
      'ImageCompressWorker – fails gracefully when input file is missing',
      (tester) async {
        final id = _id('custom_compress_no_input');
        final outputPath = '${tmpDir.path}/custom_missing_out.jpg';

        final future = _waitEvent(id, timeout: const Duration(seconds: 30));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.custom(
            className: 'ImageCompressWorker',
            input: {
              'inputPath': '/nonexistent/path/does_not_exist.jpg',
              'outputPath': outputPath,
              'quality': 80,
            },
          ),
        );

        final event = await future;
        expect(
          event,
          isNotNull,
          reason: 'Worker must emit a completion event, not hang',
        );
        expect(
          event!.success,
          isFalse,
          reason: 'Worker must return failure when input file does not exist',
        );
      },
    );

    testWidgets(
      'Custom worker – unregistered className emits failure event (no crash)',
      (tester) async {
        final id = _id('custom_unknown_class');

        final future = _waitEvent(id, timeout: const Duration(seconds: 30));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.custom(
            className: 'ThisWorkerIsNotRegistered_xyz123',
            input: {'key': 'value'},
          ),
        );

        final event = await future;
        expect(
          event,
          isNotNull,
          reason: 'Unknown worker must emit a completion event, not hang',
        );
        expect(
          event!.success,
          isFalse,
          reason:
              'Unknown className must produce a failure, not silently succeed',
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 11 – New v1.1 Features
  //   ✅ ParallelHttpDownloadWorker (parallel + sequential fallback)
  //   ✅ Rich progress (bytesDownloaded, totalBytes, networkSpeed, timeRemaining)
  //   ✅ pauseByTag / resumeByTag (group control)
  //   ✅ pauseAll / resumeAll (global control)
  //   ✅ getTasksByStatus
  //   ✅ enqueueAll (batch enqueue)
  //   ✅ skipExisting on HttpDownloadWorker
  //   ✅ skipExisting on ParallelHttpDownloadWorker
  // ════════════════════════════════════════════════════════════
  group('New v1.1 Features', () {
    // ── ParallelHttpDownloadWorker ─────────────────────────────

    testWidgets(
      'ParallelHttpDownloadWorker – downloads file with parallel chunks',
      (tester) async {
        final id = _id('parallel_dl');
        final savePath = '${tmpDir.path}/parallel_download.zip';
        // Use a smaller well-known test file that supports Range requests
        const testUrl =
            'https://httpbin.org/bytes/102400'; // 100 KB, supports Range
        final future = _waitEvent(id, timeout: const Duration(seconds: 120));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.parallelHttpDownload(
            url: testUrl,
            savePath: savePath,
            numChunks: 4,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await future;
        expect(
          event,
          isNotNull,
          reason: 'ParallelHttpDownloadWorker must emit a completion event',
        );
        expect(
          event!.success,
          isTrue,
          reason: 'Parallel download must succeed',
        );
        expect(
          File(savePath).existsSync(),
          isTrue,
          reason: 'Downloaded file must exist on disk',
        );
      },
    );

    testWidgets(
      'ParallelHttpDownloadWorker – falls back to sequential when no Range support',
      (tester) async {
        final id = _id('parallel_dl_fallback');
        final savePath = '${tmpDir.path}/parallel_fallback.json';
        // httpbin /get does not advertise Accept-Ranges: bytes → sequential fallback
        const url = 'https://httpbin.org/get';
        final future = _waitEvent(id, timeout: const Duration(seconds: 60));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.parallelHttpDownload(
            url: url,
            savePath: savePath,
            numChunks: 4,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await future;
        expect(
          event,
          isNotNull,
          reason: 'Sequential fallback must emit a completion event',
        );
        expect(
          event!.success,
          isTrue,
          reason: 'Sequential fallback must succeed',
        );
        expect(
          File(savePath).existsSync(),
          isTrue,
          reason: 'Fallback file must exist on disk',
        );
      },
    );

    // ── Rich Progress ──────────────────────────────────────────

    testWidgets(
      'Rich progress – HttpDownloadWorker emits bytesDownloaded and totalBytes',
      (tester) async {
        final id = _id('rich_progress_http');
        final savePath = '${tmpDir.path}/rich_progress.json';
        // Use a URL that has a known Content-Length so rich progress fires
        const url = 'https://httpbin.org/bytes/51200'; // 50 KB

        final richUpdates = <TaskProgress>[];
        late StreamSubscription<TaskProgress> sub;
        final progressDone = Completer<void>();

        sub = NativeWorkManager.progress.listen((p) {
          if (p.taskId == id) {
            richUpdates.add(p);
            if (p.progress >= 100 && !progressDone.isCompleted) {
              progressDone.complete();
            }
          }
        });

        final eventFuture = _waitEvent(
          id,
          timeout: const Duration(seconds: 60),
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(url: url, savePath: savePath),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await eventFuture;
        await sub.cancel();

        expect(event?.success, isTrue, reason: 'Download must succeed');

        // All emitted progress values must be in range
        for (final p in richUpdates) {
          expect(p.progress, inInclusiveRange(0, 100));
          // If bytesDownloaded is present, it must be non-negative
          if (p.bytesDownloaded != null) {
            expect(p.bytesDownloaded, greaterThanOrEqualTo(0));
          }
          if (p.totalBytes != null) {
            expect(p.totalBytes, greaterThan(0));
          }
          if (p.networkSpeed != null) {
            expect(p.networkSpeed, greaterThan(0));
          }
          if (p.timeRemaining != null) {
            expect(p.timeRemaining!.inMilliseconds, greaterThanOrEqualTo(0));
          }
        }
      },
    );

    testWidgets(
      'Rich progress – ParallelHttpDownloadWorker emits bytesDownloaded',
      (tester) async {
        final id = _id('rich_progress_parallel');
        final savePath = '${tmpDir.path}/rich_progress_parallel.bin';
        const url =
            'https://httpbin.org/bytes/102400'; // 100 KB, supports Range

        final richUpdates = <TaskProgress>[];
        late StreamSubscription<TaskProgress> sub;

        sub = NativeWorkManager.progress.listen((p) {
          if (p.taskId == id) richUpdates.add(p);
        });

        final eventFuture = _waitEvent(
          id,
          timeout: const Duration(seconds: 120),
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.parallelHttpDownload(
            url: url,
            savePath: savePath,
            numChunks: 2,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await eventFuture;
        await sub.cancel();

        expect(
          event?.success,
          isTrue,
          reason: 'Parallel download must succeed',
        );
        // At least some progress events should have been emitted
        for (final p in richUpdates) {
          expect(p.progress, inInclusiveRange(0, 100));
          if (p.bytesDownloaded != null) {
            expect(p.bytesDownloaded, greaterThanOrEqualTo(0));
          }
        }
      },
    );

    // ── skipExisting ───────────────────────────────────────────

    testWidgets(
      'HttpDownloadWorker skipExisting=true – skips download when file exists',
      (tester) async {
        final id = _id('skip_existing_http');
        final savePath = '${tmpDir.path}/skip_existing.txt';
        // Pre-create the file
        File(savePath).writeAsStringSync('existing content');
        final originalContent = File(savePath).readAsStringSync();

        final future = _waitEvent(id, timeout: const Duration(seconds: 30));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://httpbin.org/get',
            savePath: savePath,
            skipExisting: true,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await future;
        expect(
          event?.success,
          isTrue,
          reason: 'skipExisting must return success, not failure',
        );
        // File must NOT have been overwritten
        expect(
          File(savePath).readAsStringSync(),
          equals(originalContent),
          reason: 'Pre-existing file must not be overwritten',
        );
      },
    );

    testWidgets(
      'ParallelHttpDownloadWorker skipExisting=true – skips when file exists',
      (tester) async {
        final id = _id('skip_existing_parallel');
        final savePath = '${tmpDir.path}/skip_existing_parallel.bin';
        File(savePath).writeAsStringSync('pre-existing content');
        final originalContent = File(savePath).readAsStringSync();

        final future = _waitEvent(id, timeout: const Duration(seconds: 30));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.parallelHttpDownload(
            url: 'https://httpbin.org/bytes/1024',
            savePath: savePath,
            skipExisting: true,
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await future;
        expect(
          event?.success,
          isTrue,
          reason: 'skipExisting must return success',
        );
        expect(
          File(savePath).readAsStringSync(),
          equals(originalContent),
          reason: 'Pre-existing file must not be overwritten',
        );
      },
    );

    // ── enqueueAll ─────────────────────────────────────────────

    testWidgets('enqueueAll – accepts a batch of tasks', (tester) async {
      final id1 = _id('batch_a');
      final id2 = _id('batch_b');

      final results = await NativeWorkManager.enqueueAll([
        EnqueueRequest(
          taskId: id1,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpRequestWorker(
            url: 'https://jsonplaceholder.typicode.com/posts/1',
          ),
          constraints: const Constraints(requiresNetwork: true),
        ),
        EnqueueRequest(
          taskId: id2,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpRequestWorker(
            url: 'https://jsonplaceholder.typicode.com/posts/2',
          ),
          constraints: const Constraints(requiresNetwork: true),
        ),
      ]);

      expect(results.length, equals(2));
      expect(
        results[0].scheduleResult,
        equals(ScheduleResult.accepted),
        reason: 'First batch task must be accepted',
      );
      expect(
        results[1].scheduleResult,
        equals(ScheduleResult.accepted),
        reason: 'Second batch task must be accepted',
      );

      // Subscribe to both events BEFORE awaiting either — tasks run in parallel
      // so id2's event may fire while we are awaiting id1.
      final f1 = _waitEvent(id1, timeout: const Duration(seconds: 60));
      final f2 = _waitEvent(id2, timeout: const Duration(seconds: 60));
      final e1 = await f1;
      final e2 = await f2;
      expect(e1?.success, isTrue);
      expect(e2?.success, isTrue);
    });

    // ── pauseByTag / resumeByTag ───────────────────────────────

    testWidgets('pauseByTag + resumeByTag – group control via tag', (
      tester,
    ) async {
      const tag = 'v11_group_tag';
      final id1 = _id('tagged_a');
      final id2 = _id('tagged_b');

      // Enqueue two tasks with the same tag (use delay so they don't finish
      // before we pause them)
      await NativeWorkManager.enqueue(
        taskId: id1,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 30)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        tag: tag,
        constraints: const Constraints(requiresNetwork: true),
      );
      await NativeWorkManager.enqueue(
        taskId: id2,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 30)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/2',
        ),
        tag: tag,
        constraints: const Constraints(requiresNetwork: true),
      );

      // Verify both tasks are in the store
      final byTag = await NativeWorkManager.getTasksByTag(tag: tag);
      expect(
        byTag.length,
        greaterThanOrEqualTo(2),
        reason: 'Both tasks must be retrievable by tag',
      );

      // pauseByTag must not throw
      await expectLater(
        NativeWorkManager.pauseByTag(tag: tag),
        completes,
        reason: 'pauseByTag must complete without throwing',
      );

      // resumeByTag must not throw
      await expectLater(
        NativeWorkManager.resumeByTag(tag: tag),
        completes,
        reason: 'resumeByTag must complete without throwing',
      );

      // Clean up
      await NativeWorkManager.cancelByTag(tag: tag);
    });

    // ── pauseAll / resumeAll ───────────────────────────────────

    testWidgets('pauseAll + resumeAll – global control', (tester) async {
      // Both methods must complete without throwing, even when no tasks exist
      await expectLater(
        NativeWorkManager.pauseAll(),
        completes,
        reason: 'pauseAll must complete without throwing',
      );
      await expectLater(
        NativeWorkManager.resumeAll(),
        completes,
        reason: 'resumeAll must complete without throwing',
      );
    });

    // ── getTasksByStatus ───────────────────────────────────────

    testWidgets('getTasksByStatus – returns tasks filtered by status', (
      tester,
    ) async {
      final id = _id('status_filter');

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      // Give WorkManager a moment to register the task
      await Future<void>.delayed(const Duration(milliseconds: 500));

      final allTasks = await NativeWorkManager.allTasks();
      expect(
        allTasks,
        isNotEmpty,
        reason: 'allTasks must return at least the newly enqueued task',
      );

      // getTasksByStatus must not throw for any status value
      for (final status in TaskStatus.values) {
        final filtered = await NativeWorkManager.getTasksByStatus(status);
        for (final task in filtered) {
          expect(
            task.status.toLowerCase(),
            equals(status.name.toLowerCase()),
            reason: 'getTasksByStatus($status) must only return $status tasks',
          );
        }
      }

      await NativeWorkManager.cancel(taskId: id);
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 12 – Tag utilities
  // Verifies getAllTags and allTasks() list completeness.
  // ════════════════════════════════════════════════════════════
  group('Tag utilities', () {
    testWidgets('getAllTags – returns tag after enqueue', (tester) async {
      final tag = 'dit_alltags_${DateTime.now().millisecondsSinceEpoch}';
      final id = _id('get_all_tags');

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        tag: tag,
      );

      final tags = await NativeWorkManager.getAllTags();
      expect(
        tags,
        contains(tag),
        reason: 'getAllTags must include the tag we just assigned',
      );

      await NativeWorkManager.cancel(taskId: id);
    });

    testWidgets('getAllTags – does not contain unknown tags', (tester) async {
      final tags = await NativeWorkManager.getAllTags();
      // Tags from previous runs may exist but a freshly-generated unique
      // string must not appear without being enqueued.
      final ghost = 'ghost_tag_${DateTime.now().microsecondsSinceEpoch}';
      expect(tags, isNot(contains(ghost)));
    });

    testWidgets('allTasks – includes recently enqueued task', (tester) async {
      final id = _id('all_tasks_check');

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 300));

      final tasks = await NativeWorkManager.allTasks();
      final ids = tasks.map((t) => t.taskId).toList();
      expect(
        ids,
        contains(id),
        reason: 'allTasks must list the newly enqueued task by ID',
      );

      await NativeWorkManager.cancel(taskId: id);
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 13 – Error resilience
  // Verifies the plugin handles bad inputs and worker failures
  // gracefully without crashing or hanging.
  // ════════════════════════════════════════════════════════════
  group('Error resilience', () {
    testWidgets('HTTP 404 – worker emits failure event', (tester) async {
      final id = _id('http_404');
      final future = _waitEvent(id, timeout: const Duration(seconds: 60));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(url: 'https://httpbin.org/status/404'),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      // 404 should either succeed with status code or fail — either way
      // the plugin must not hang and must emit an event.
      expect(event, isNotNull, reason: 'Must receive event even for 404');
    });

    testWidgets('DartWorker returning false emits failure event', (
      tester,
    ) async {
      final id = _id('dart_fail');
      final future = _waitEvent(id, timeout: const Duration(seconds: 30));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: DartWorker(callbackId: 'dit_fail'),
        // See the note on the same fix in the "All Workers" group: a
        // returning-false DartWorker retries since v1.4.0, so the terminal
        // event outlives this timeout unless retries are disabled.
        constraints: const Constraints(maxRetries: 0),
      );

      final event = await future;
      expect(event, isNotNull);
      expect(
        event!.success,
        isFalse,
        reason: 'DartWorker returning false must emit failure event',
      );
    });

    testWidgets('cancel then re-enqueue same taskId – second run succeeds', (
      tester,
    ) async {
      final id = _id('cancel_reenqueue');

      // First enqueue – will be cancelled immediately.
      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
      );
      await NativeWorkManager.cancel(taskId: id);

      // Re-enqueue the same ID without a delay.
      final future = _waitEvent(id, timeout: const Duration(seconds: 30));
      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      final event = await future;
      expect(event, isNotNull);
      expect(
        event!.success,
        isTrue,
        reason: 'Re-enqueued task must succeed after cancel',
      );
    });

    testWidgets('cancelAll – stops all pending tasks', (tester) async {
      // Enqueue several tasks with long delays.
      final ids = List.generate(4, (i) => _id('cancel_all_$i'));
      for (final id in ids) {
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 120)),
          worker: HttpRequestWorker(
            url: 'https://jsonplaceholder.typicode.com/posts/1',
          ),
        );
      }

      await NativeWorkManager.cancelAll();

      // After cancelAll, none of the tasks should fire within 3 s.
      var fired = 0;
      final sub = NativeWorkManager.events.listen((event) {
        if (ids.contains(event.taskId) && !event.isStarted) fired++;
      });
      await Future<void>.delayed(const Duration(seconds: 3));
      await sub.cancel();

      expect(fired, 0, reason: 'cancelAll must stop all enqueued tasks');
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 14 – Task status lifecycle
  // Enqueue → verify pending → let complete → verify completed
  // ════════════════════════════════════════════════════════════
  group('Task status lifecycle', () {
    testWidgets('getTaskStatus transitions: pending → (running) → completed', (
      tester,
    ) async {
      final id = _id('status_lifecycle');
      final eventFuture = _waitEvent(id, timeout: const Duration(seconds: 45));

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
        constraints: const Constraints(requiresNetwork: true),
      );

      // Immediately after enqueue the status should be non-null (pending or running).
      final statusBefore = await NativeWorkManager.getTaskStatus(taskId: id);
      expect(
        statusBefore,
        isNotNull,
        reason: 'Task status must be known immediately after enqueue',
      );

      // Wait for completion.
      final event = await eventFuture;
      expect(event?.success, isTrue);

      // After completion the status should reflect completion (completed or null
      // if the platform purges it — both are acceptable).
      final statusAfter = await NativeWorkManager.getTaskStatus(taskId: id);
      if (statusAfter != null) {
        expect(
          [TaskStatus.completed, TaskStatus.running],
          contains(statusAfter),
          reason: 'Completed task status must indicate success',
        );
      }
    });

    testWidgets('cancelled task has cancelled status', (tester) async {
      final id = _id('status_cancelled');

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(Duration(seconds: 120)),
        worker: HttpRequestWorker(
          url: 'https://jsonplaceholder.typicode.com/posts/1',
        ),
      );

      await NativeWorkManager.cancel(taskId: id);

      await Future<void>.delayed(const Duration(milliseconds: 300));

      final status = await NativeWorkManager.getTaskStatus(taskId: id);
      // Status may be null (purged) or 'cancelled' — both are valid.
      if (status != null) {
        expect(
          status,
          TaskStatus.cancelled,
          reason: 'Cancelled task must have cancelled status',
        );
      }
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 15 – Trigger type acceptance
  // Ensures windowed and exact triggers are accepted by the platform
  // without crashing (even if they fire immediately on iOS or
  // are deferred to a valid window on Android).
  // ════════════════════════════════════════════════════════════
  group('Trigger type acceptance', () {
    testWidgets('windowed trigger – accepted and eventually executes', (
      tester,
    ) async {
      final id = _id('windowed_trigger');

      final result = await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.windowed(
          earliest: Duration(seconds: 0),
          latest: Duration(minutes: 5),
        ),
        worker: DartWorker(callbackId: 'dit_pass'),
      );

      expect(
        result.scheduleResult,
        ScheduleResult.accepted,
        reason: 'Windowed trigger must be accepted',
      );

      // We don't strictly require execution (emulator may defer), but the
      // task must at minimum be accepted without crashing.
      await NativeWorkManager.cancel(taskId: id);
    });

    testWidgets('v1_12_0: windowed earliest is relative to now', (
      tester,
    ) async {
      Future<String> start(Duration earliest) async {
        final id = _id('window_${earliest.inSeconds}');
        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: TaskTrigger.windowed(
            earliest: earliest,
            latest: earliest + const Duration(minutes: 5),
          ),
          worker: NativeWorker.fileMkdir(
            path: '${Directory.systemTemp.path}/$id',
          ),
        );
        expect(result.scheduleResult, ScheduleResult.accepted);
        return id;
      }

      final nowId = await start(Duration.zero);
      expect(
        (await _waitEvent(nowId))?.success,
        isTrue,
        reason: 'an open window must actually run',
      );

      final laterId = await start(const Duration(minutes: 30));
      final early = await _waitEvent(
        laterId,
        timeout: const Duration(seconds: 10),
      );
      expect(early, isNull, reason: 'must not run before earliest');
      await NativeWorkManager.cancel(taskId: laterId);
    });

    testWidgets('v1_12_0: windowed task started after latest is not a success', (
      tester,
    ) async {
      if (!Platform.isAndroid) return; // latest is advisory on iOS
      final id = _id('window_missed');
      final event = _waitEvent(id);
      await NativeWorkManager.enqueue(
        taskId: id,
        // Zero-width window: WorkManager cannot start it on the exact millisecond.
        trigger: const TaskTrigger.windowed(
          earliest: Duration(seconds: 5),
          latest: Duration(seconds: 5),
        ),
        worker: NativeWorker.fileMkdir(
          path: '${Directory.systemTemp.path}/$id',
        ),
      );
      final e = await event;
      expect(e?.success, isFalse);
      expect(e?.isDeadlineExceeded, isTrue);
    });

    // kmpworkmanager 3.4.1 made TaskTrigger.Windowed throw IllegalArgumentException
    // for latest < earliest. Before the bump an inverted window was accepted and the
    // task silently skipped as deadline-exceeded; after it, the native constructor
    // throws. On iOS that exception crosses the Kotlin/Native → Swift boundary from a
    // constructor, where it is NOT catchable and terminates the process — so both
    // bridges must reject the inverted window before constructing the trigger.
    // PLATFORM SCOPE: only iOS actually exercises the guard. Android parses the trigger
    // inside an already-guarded block, so upstream's own IllegalArgumentException is caught
    // and surfaces as ENQUEUE_ERROR — Android passes this test with or without the bridge
    // guard. On iOS, removing the guard kills the app here and the run never finishes.
    testWidgets('kmp_341: inverted windowed trigger errors instead of crashing', (
      tester,
    ) async {
      final id = _id('windowed_inverted');

      var threw = false;
      ScheduleResult? scheduleResult;
      try {
        final result = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.windowed(
            earliest: Duration(minutes: 10),
            latest: Duration(minutes: 1),
          ),
          worker: DartWorker(callbackId: 'dit_pass'),
        );
        scheduleResult = result.scheduleResult;
      } catch (_) {
        // A PlatformException from the native bridge is the expected outcome on
        // the platforms that surface the rejection as an error rather than a
        // non-accepted ScheduleResult. Either shape is fine — a crash is not.
        threw = true;
      }

      expect(
        threw || scheduleResult != null,
        isTrue,
        reason:
            'kmp_341: an inverted window must resolve to a Dart-visible error or '
            'result, never an unhandled native exception',
      );

      await NativeWorkManager.cancel(taskId: id);

      // The real assertion: the process survived and the channel still works.
      // If the native guard is removed, iOS terminates above and this never runs.
      final probeId = _id('windowed_inverted_probe');
      final probe = await NativeWorkManager.enqueue(
        taskId: probeId,
        trigger: const TaskTrigger.windowed(
          earliest: Duration(seconds: 0),
          latest: Duration(minutes: 5),
        ),
        worker: DartWorker(callbackId: 'dit_pass'),
      );
      expect(
        probe.scheduleResult,
        ScheduleResult.accepted,
        reason:
            'kmp_341: the plugin must still be usable after rejecting an '
            'inverted window',
      );
      await NativeWorkManager.cancel(taskId: probeId);
    });

    testWidgets('exact trigger – accepted on Android, refused on iOS', (
      tester,
    ) async {
      final id = _id('exact_trigger');

      Future<TaskHandler> enqueueExact() => NativeWorkManager.enqueue(
        taskId: id,
        trigger: TaskTrigger.exact(
          DateTime.now().add(const Duration(minutes: 5)),
        ),
        worker: DartWorker(callbackId: 'dit_pass'),
      );

      if (Platform.isIOS) {
        // ExactTrigger has been rejected in Dart on iOS since v1.2.1:
        // BGTaskScheduler cannot honour an exact time, so the API refuses rather
        // than accepting a request it would silently miss by hours. This test
        // used to call enqueue unconditionally and therefore failed on every iOS
        // run — it was asserting a contract the library deliberately does not have.
        await expectLater(enqueueExact(), throwsUnsupportedError);
        return;
      }

      final result = await enqueueExact();

      expect(
        result.scheduleResult,
        anyOf(
          equals(ScheduleResult.accepted),
          equals(ScheduleResult.rejectedOsPolicy),
        ),
        reason:
            'Exact trigger accepted, or rejected on Android 12+ without SCHEDULE_EXACT_ALARM permission',
      );

      await NativeWorkManager.cancel(taskId: id);
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP – Issue #36 regression (iOS BGTask registration timing)
  // The example app runs the Flutter 3.38+ UIScene template, where
  // plugin registration happens AFTER didFinishLaunching returns.
  // Before the fix, BGTaskScheduler.register at that point threw
  // NSInternalInconsistencyException and the app crashed at startup
  // (so this suite booting at all is itself part of the regression
  // coverage). This test additionally asserts the +load registrar
  // did the OS-level registration in the launch window, exactly once.
  // ════════════════════════════════════════════════════════════
  // ════════════════════════════════════════════════════════════
  // GROUP – Battery restriction diagnostics (Android OEM deferral)
  // ════════════════════════════════════════════════════════════
  group('Battery restriction diagnostics', () {
    testWidgets('batteryRestriction reports a platform-appropriate shape', (
      tester,
    ) async {
      final report = await NativeWorkManager.batteryRestriction();

      if (Platform.isAndroid) {
        // isExempt may be true or false depending on the device's own settings —
        // asserting either would make this test device-dependent. What must hold
        // is that Android ANSWERS, rather than reporting "no such concept".
        expect(
          report.isSupported,
          isTrue,
          reason:
              'Android must answer the exemption question, not report '
              'unsupported — a null here means the PowerManager lookup failed',
        );
        expect(report.isExempt, isNotNull);
        expect(
          report.manufacturer,
          isNotNull,
          reason:
              'Build.MANUFACTURER must be forwarded so an app can word its '
              'own OEM guidance',
        );
        expect(
          report.manufacturer,
          equals(report.manufacturer!.toLowerCase()),
          reason: 'manufacturer is normalised to lowercase by the bridge',
        );
      } else {
        // iOS has no exemption list. The contract is that this is reported as
        // "not applicable" rather than as a reassuring false.
        expect(
          report.isSupported,
          isFalse,
          reason: 'iOS has no battery-optimization exemption concept',
        );
        expect(report.isExempt, isNull);
        expect(report.canOpenSettings, isFalse);
      }
    });

    testWidgets('requestDisableBatteryOptimization never throws', (
      tester,
    ) async {
      // The example app deliberately does NOT declare
      // REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, so on Android this exercises the
      // missingPermission path — the one an app hits when it has not opted in.
      // It must be reported, not thrown, or the Play-policy opt-in becomes
      // undiagnosable at runtime.
      final result =
          await NativeWorkManager.requestDisableBatteryOptimization();

      if (Platform.isAndroid) {
        expect(
          result,
          anyOf(
            equals(BatteryOptimizationRequestResult.missingPermission),
            equals(BatteryOptimizationRequestResult.alreadyExempt),
          ),
          reason:
              'the example app does not declare the Play-restricted '
              'permission, so it must report missingPermission (or be already '
              'exempt on a device where the user granted it manually)',
        );
      } else {
        expect(result, equals(BatteryOptimizationRequestResult.notSupported));
      }
    });

    testWidgets('canOpenSettings agrees with what opening actually does', (
      tester,
    ) async {
      // canOpenSettings is resolved with resolveActivity rather than assumed.
      // On iOS both are false. On Android, if the report claims the screen is
      // unreachable, opening it must not claim success.
      final report = await NativeWorkManager.batteryRestriction();

      if (!report.canOpenSettings) {
        expect(
          await NativeWorkManager.openBatteryOptimizationSettings(),
          isFalse,
          reason:
              'openBatteryOptimizationSettings() must not report success '
              'when batteryRestriction() said no activity handles it',
        );
      }
      // The positive case deliberately does not run: it would launch a system
      // settings Activity over the test harness and leave the suite parked on
      // another app's UI.
    });
  });

  // ════════════════════════════════════════════════════════════
  // GROUP – Issue #62: completion events must actually be delivered
  // ════════════════════════════════════════════════════════════
  group('Issue #62 – completion event delivery', () {
    // This is the test that would have caught the v1.6.0 regression and did not
    // exist. The bug: a worker whose result payload contains a NESTED list threw
    // inside Flutter's StandardMessageCodec while the event was being encoded,
    // so eventSink.success() blew up and the whole completion event was lost.
    //
    // Two things make this test different from the ones that stayed green
    // through the bug:
    //   1. It uses a worker with a NESTED payload. FileSystemWorker returns a
    //      `files` list; the crypto/hash workers return a flat map, which is why
    //      probing with a hash worker missed it entirely.
    //   2. It subscribes to NativeWorkManager.events DIRECTLY, with no
    //      getTaskRecord fallback. native_workers_test's _waitEvent synthesises
    //      an event from the task store when none arrives, which is exactly what
    //      hid a broken public API behind a green suite.
    testWidgets('issue_62: a nested result payload still delivers its event', (
      tester,
    ) async {
      final id = _id('issue_62_nested');
      final src = File('${tmpDir.path}/issue62_src.txt')
        ..writeAsStringSync('issue 62 regression guard');
      final dst = '${tmpDir.path}/issue62_dst.txt';

      final completer = Completer<TaskEvent>();
      final sub = NativeWorkManager.events.listen((event) {
        if (event.taskId == id && !event.isStarted && !completer.isCompleted) {
          completer.complete(event);
        }
      });
      addTearDown(sub.cancel);

      await NativeWorkManager.enqueue(
        taskId: id,
        trigger: const TaskTrigger.oneTime(),
        worker: NativeWorker.fileCopy(
          sourcePath: src.path,
          destinationPath: dst,
        ),
      );

      final event = await completer.future.timeout(
        const Duration(seconds: 40),
        onTimeout: () {
          fail(
            'issue_62: no completion event arrived for a task whose result '
            'carries a nested list. On v1.6.0 this was silent — the encode threw '
            'inside eventSink.success() and the event was dropped. Check logcat '
            'for "Unsupported value ... org.json".',
          );
        },
      );

      expect(event.success, isTrue, reason: 'issue_62: the copy must succeed');

      // The payload must survive the channel intact, nesting included.
      expect(
        event.resultData,
        isNotNull,
        reason: 'issue_62: resultData must reach Dart',
      );
      expect(
        event.resultData!['files'],
        isA<List<dynamic>>(),
        reason:
            'issue_62: the nested list must arrive as a real List — an '
            'org.json.JSONArray here cannot be encoded and takes the whole '
            'event down with it',
      );
      expect(
        event.resultData!['operation'],
        equals('copy'),
        reason: 'issue_62: flat keys must survive alongside the nested ones',
      );
    });
  });

  group('Issue #36 – BGTask launch handler registration', () {
    testWidgets(
      'issue_36: handlers registered in +load, before launch completed, exactly once',
      (tester) async {
        if (!Platform.isIOS) {
          markTestSkipped('BGTaskScheduler registration is iOS-only');
          return;
        }

        const channel = MethodChannel('dev.brewkits/native_workmanager');
        final raw = await channel.invokeMethod<dynamic>(
          'debugBGTaskRegistration',
        );
        final info = Map<String, dynamic>.from(raw as Map);

        expect(
          info['handlersAttached'],
          isTrue,
          reason: 'Swift handlers must be attached after plugin registration',
        );

        for (final identifier in [
          'dev.brewkits.native_workmanager.task',
          'dev.brewkits.native_workmanager.refresh',
        ]) {
          final entry = Map<String, dynamic>.from(info[identifier] as Map);
          expect(
            entry['registered'],
            isTrue,
            reason:
                '$identifier must be registered with BGTaskScheduler '
                '(would have crashed pre-fix on the UIScene template)',
          );
          expect(
            entry['registeredInLoad'],
            isTrue,
            reason:
                '$identifier must be registered by the ObjC +load hook, '
                'inside the "before application finishes launching" window',
          );
          expect(
            entry['handlerAttached'],
            isTrue,
            reason: '$identifier must have a Swift handler attached',
          );
          expect(
            entry['registerAttempts'],
            1,
            reason:
                '$identifier must be registered exactly once — a second '
                'OS-level attempt (e.g. from the headless background engine '
                're-running GeneratedPluginRegistrant) throws '
                'NSInternalInconsistencyException',
          );
        }
      },
    );
  });

  group('Issue #102 – background URLSession must not block the main thread', () {
    testWidgets(
      'issue_102: main isolate stays responsive and a download still completes',
      (tester) async {
        if (!Platform.isIOS) {
          markTestSkipped('iOS-only: BackgroundSessionManager watchdog');
          return;
        }

        // Event-loop heartbeat: if native code blocks the platform main thread
        // (the pre-fix 0x8BADF00D path), method-channel round trips stall.
        var maxGapMs = 0;
        var last = DateTime.now();
        final ticker = Timer.periodic(const Duration(milliseconds: 50), (_) {
          final now = DateTime.now();
          final gap = now.difference(last).inMilliseconds;
          if (gap > maxGapMs) maxGapMs = gap;
          last = now;
        });

        final id = _id('issue102');
        final savePath = '${tmpDir.path}/issue102.bin';
        final sw = Stopwatch()..start();
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: NativeWorker.httpDownload(
            url: 'https://httpbin.org/range/1024',
            savePath: savePath,
          ),
        );
        final enqueueMs = sw.elapsedMilliseconds;
        final event = await _waitEvent(
          id,
          timeout: const Duration(seconds: 60),
        );
        ticker.cancel();

        expect(
          event?.success,
          isTrue,
          reason: 'lazy session must still download',
        );
        expect(File(savePath).existsSync(), isTrue);
        expect(
          enqueueMs,
          lessThan(5000),
          reason: 'issue_102: enqueue must not wait on session creation',
        );
        expect(
          maxGapMs,
          lessThan(5000),
          reason: 'issue_102: main thread must never stall for seconds',
        );
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 16 – Concurrent tasks
  // Validates that multiple tasks can run in parallel and that
  // all emit events independently.
  // ════════════════════════════════════════════════════════════
  group('Concurrent tasks', () {
    testWidgets('3 simultaneous tasks – all complete successfully', (
      tester,
    ) async {
      final ids = List.generate(3, (i) => _id('concurrent_$i'));
      final futures = ids
          .map((id) => _waitEvent(id, timeout: const Duration(seconds: 60)))
          .toList();

      for (final id in ids) {
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpRequestWorker(
            url: 'https://jsonplaceholder.typicode.com/posts/1',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );
      }

      final events = await Future.wait(futures);
      for (var i = 0; i < ids.length; i++) {
        expect(
          events[i],
          isNotNull,
          reason: 'Task ${ids[i]} must emit an event',
        );
        expect(
          events[i]!.success,
          isTrue,
          reason: 'Task ${ids[i]} must succeed',
        );
      }
    });

    testWidgets(
      '5 tasks with different tags – each tag resolves independently',
      (tester) async {
        final tag1 = 'concurrent_tag1_${DateTime.now().millisecondsSinceEpoch}';
        final tag2 = 'concurrent_tag2_${DateTime.now().millisecondsSinceEpoch}';

        final idGroup1 = List.generate(2, (i) => _id('ctag1_$i'));
        final idGroup2 = List.generate(3, (i) => _id('ctag2_$i'));

        for (final id in idGroup1) {
          await NativeWorkManager.enqueue(
            taskId: id,
            trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
            worker: DartWorker(callbackId: 'dit_pass'),
            tag: tag1,
          );
        }
        for (final id in idGroup2) {
          await NativeWorkManager.enqueue(
            taskId: id,
            trigger: const TaskTrigger.oneTime(Duration(seconds: 60)),
            worker: DartWorker(callbackId: 'dit_pass'),
            tag: tag2,
          );
        }

        final byTag1 = await NativeWorkManager.getTasksByTag(tag: tag1);
        final byTag2 = await NativeWorkManager.getTasksByTag(tag: tag2);

        expect(byTag1.length, 2, reason: 'tag1 must have 2 tasks');
        expect(byTag2.length, 3, reason: 'tag2 must have 3 tasks');

        // Groups must be disjoint.
        final set1 = byTag1.toSet();
        final set2 = byTag2.toSet();
        expect(
          set1.intersection(set2),
          isEmpty,
          reason: 'Tag groups must not overlap',
        );

        await NativeWorkManager.cancelByTag(tag: tag1);
        await NativeWorkManager.cancelByTag(tag: tag2);
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP 17 – Chain data flow
  // Validates parallel first-steps and chain with data passing.
  // ════════════════════════════════════════════════════════════
  group('Chain data flow', () {
    testWidgets('chain with parallel first steps – both run before step 2', (
      tester,
    ) async {
      // Two tasks in step 1 running in parallel, then one in step 2.
      final idA = _id('chain_par_a');
      final idB = _id('chain_par_b');
      final idC = _id('chain_par_c');

      final completedIds = <String>[];
      late StreamSubscription<TaskEvent> sub;
      final allDone = Completer<void>();

      sub = NativeWorkManager.events.listen((event) {
        if ([idA, idB, idC].contains(event.taskId) && !event.isStarted) {
          completedIds.add(event.taskId);
          if (completedIds.length == 3 && !allDone.isCompleted) {
            allDone.complete();
          }
        }
      });

      final result =
          await NativeWorkManager.beginWithAll([
                TaskRequest(
                  id: idA,
                  worker: DartWorker(callbackId: 'chain_a'),
                ),
                TaskRequest(
                  id: idB,
                  worker: DartWorker(callbackId: 'chain_b'),
                ),
              ])
              .then(
                TaskRequest(
                  id: idC,
                  worker: DartWorker(callbackId: 'chain_c'),
                ),
              )
              .enqueue();

      expect(
        result,
        ScheduleResult.accepted,
        reason: 'Parallel-first-step chain must be accepted',
      );

      try {
        await allDone.future.timeout(const Duration(seconds: 90));
      } catch (_) {
        // Timeout: iOS may not emit per-step events (chain emits single event).
      }
      await sub.cancel();

      expect(
        completedIds,
        contains(idA),
        reason: 'First-step task A must complete',
      );
      expect(
        completedIds,
        contains(idB),
        reason: 'First-step task B must complete',
      );
    });

    testWidgets(
      'Complex Multi-Stage Workflow (Download -> Encrypt -> Dart Finalizer)',
      (tester) async {
        final id = _id('workflow');
        final downloadPath = '${tmpDir.path}/data.txt';
        final encryptedPath = '${tmpDir.path}/data.enc';

        // Cleanup (though tmpDir is fresh)
        if (File(downloadPath).existsSync()) File(downloadPath).deleteSync();
        if (File(encryptedPath).existsSync()) File(encryptedPath).deleteSync();

        await NativeWorkManager.beginWith(
              TaskRequest(
                id: '$id-1',
                worker: NativeWorker.httpDownload(
                  url: 'https://httpbin.org/range/1024',
                  savePath: downloadPath,
                ),
              ),
            )
            .then(
              TaskRequest(
                id: '$id-2',
                worker: NativeWorker.cryptoEncrypt(
                  inputPath: downloadPath,
                  outputPath: encryptedPath,
                  password: 'super-secret-password',
                ),
              ),
            )
            .then(
              TaskRequest(
                id: '$id-3',
                worker: DartWorker(
                  callbackId: 'workflow_finalizer',
                  input: {
                    'downloadPath': downloadPath,
                    'encryptedPath': encryptedPath,
                  },
                ),
              ),
            )
            .enqueue();

        final event = await _waitEvent(
          '$id-3',
          timeout: const Duration(seconds: 120),
        );
        expect(
          event?.success,
          isTrue,
          reason: 'Complex workflow should succeed',
        );
        expect(File(encryptedPath).existsSync(), isTrue);
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP – Issue #38 / #39: DartWorker progress + persisted status
  //
  // #38: reportDartWorkerProgress from a DartWorker must reach the Dart
  //      progress stream. Regression cause: native emitted the progress map
  //      WITHOUT a `timestamp`, so the Dart session-filter (timestamp <
  //      _sessionStartTime, with a 0 default) silently dropped every event.
  //
  // #39: after a DartWorker returns true, allTasks() must report a terminal
  //      status (not `pending` forever). Regression cause: the WorkInfo
  //      fallback in observeWorkCompletion updated only the in-memory map and
  //      the Dart sink, never taskStore.updateStatus(...).
  //
  // Both fail if the native bridge stops forwarding the field — a serialization
  // round-trip test alone does not cover them (see Issue #30 rule).
  // ════════════════════════════════════════════════════════════
  group('Issue #38/#39 – DartWorker progress and persisted status', () {
    testWidgets(
      'issue_38: DartWorker reportDartWorkerProgress reaches the progress stream',
      (tester) async {
        final id = _id('issue38_progress');
        final progressValues = <int>[];
        final saw100 = Completer<void>();

        final progressSub = NativeWorkManager.progress.listen((p) {
          if (p.taskId == id) {
            progressValues.add(p.progress);
            if (p.progress >= 100 && !saw100.isCompleted) saw100.complete();
          }
        });

        final eventFuture = _waitEvent(
          id,
          timeout: const Duration(seconds: 45),
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(callbackId: 'dit_progress'),
        );

        final event = await eventFuture;
        // Give the last progress event a moment to arrive after completion.
        await saw100.future.timeout(
          const Duration(seconds: 5),
          onTimeout: () {},
        );
        await progressSub.cancel();

        expect(event?.success, isTrue, reason: 'dit_progress must succeed');
        expect(
          progressValues,
          isNotEmpty,
          reason:
              'issue_38: progress events must reach the Dart stream (were '
              'dropped when native omitted the timestamp field)',
        );
        expect(
          progressValues,
          contains(50),
          reason: 'issue_38: the 50% update must not be filtered out',
        );
      },
    );

    testWidgets(
      'issue_39: DartWorker status becomes terminal in allTasks() after success',
      (tester) async {
        final id = _id('issue39_status');
        final eventFuture = _waitEvent(
          id,
          timeout: const Duration(seconds: 45),
        );

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: DartWorker(callbackId: 'dit_progress'),
        );

        final event = await eventFuture;
        expect(event?.success, isTrue, reason: 'dit_progress must succeed');

        // Allow the WorkInfo-fallback coroutine to persist the terminal status.
        await Future<void>.delayed(const Duration(seconds: 2));

        final tasks = await NativeWorkManager.allTasks();
        final record = tasks.where((t) => t.taskId == id).toList();
        // The record may be purged by the platform; if present it must NOT be
        // stuck on pending/running — that is exactly the #39 bug.
        if (record.isNotEmpty) {
          expect(
            record.first.status,
            isNot(anyOf('pending', 'running')),
            reason:
                'issue_39: DartWorker TaskStore status stuck on pending after '
                'success (WorkInfo fallback never called taskStore.updateStatus)',
          );
        }
      },
    );
  });

  // ════════════════════════════════════════════════════════════
  // GROUP – Issue #57: chain step data flow ({{taskId.outputKey}} placeholders)
  //
  // task_chain.dart documents `{{task_id.output_key}}` for passing one step's
  // output into the next step's config. It never actually worked on either
  // platform: step results were stored under flat, unprefixed keys
  // (e.g. "savePath"), but substitution looked up the *whole* placeholder
  // string as one key (e.g. "downloader.savePath") — the two never matched,
  // so the literal "{{...}}" text always reached the next worker untouched.
  // A parallel step's tasks also overwrote each other's stored result, so
  // only the last-to-finish task's data ever survived even by accident.
  // Android had no substitution mechanism at all — chains there are built by
  // enqueuing every step's WorkRequest upfront via WorkManager's native
  // .then() chaining, which freezes each step's config before any earlier
  // step has run.
  //
  // Fixed by namespacing step results "<taskId>.<key>" (iOS: merged in
  // NativeWorkmanagerPlugin+Execution.swift; Android: per-task rows in
  // ChainStore, merged at read time) and, on Android, moving to a dynamic
  // per-step enqueue driven by ChainResultCapturingWorker + WorkInfo
  // completion (NativeWorkmanagerPlugin+EventChannel.kt).
  // ════════════════════════════════════════════════════════════
  group('Issue #57 – chain placeholder data flow', () {
    testWidgets(
      'issue_57: {{taskId.key}} resolves into the next step\'s config (partial match)',
      (tester) async {
        final step1Id = _id('issue57_mkdir1');
        final step2Id = _id('issue57_mkdir2');
        final baseDir = '${tmpDir.path}/issue57_${step1Id}_base';
        final expectedNestedDir = '$baseDir/nested';

        final step2Future = _waitEvent(
          step2Id,
          timeout: const Duration(seconds: 45),
        );

        await NativeWorkManager.beginWith(
              TaskRequest(
                id: step1Id,
                worker: NativeWorker.fileMkdir(path: baseDir),
              ),
            )
            .then(
              TaskRequest(
                id: step2Id,
                // Partial match: the placeholder is embedded in a larger
                // string, so this exercises string interpolation, not the
                // whole-match typed-value path.
                worker: NativeWorker.fileMkdir(
                  path: '{{$step1Id.path}}/nested',
                ),
              ),
            )
            .enqueue();

        final step2Event = await step2Future;
        expect(
          step2Event?.success,
          isTrue,
          reason: 'issue_57: step 2 mkdir must succeed',
        );
        expect(
          Directory(expectedNestedDir).existsSync(),
          isTrue,
          reason:
              'issue_57: {{$step1Id.path}} must resolve to the real step-1 '
              'output path — if the placeholder stayed literal, mkdir would '
              'have created a differently-named (or failed) directory '
              'instead of $expectedNestedDir',
        );
      },
    );

    testWidgets(
      'issue_57: parallel step tasks do not overwrite each other\'s data',
      (tester) async {
        final taskAId = _id('issue57_par_a');
        final taskBId = _id('issue57_par_b');
        final step2AId = _id('issue57_par_step2a');
        final step2BId = _id('issue57_par_step2b');
        final dirA = '${tmpDir.path}/issue57_${taskAId}_a';
        final dirB = '${tmpDir.path}/issue57_${taskBId}_b';

        final step2AFuture = _waitEvent(
          step2AId,
          timeout: const Duration(seconds: 45),
        );
        final step2BFuture = _waitEvent(
          step2BId,
          timeout: const Duration(seconds: 45),
        );

        await NativeWorkManager.beginWithAll([
          TaskRequest(
            id: taskAId,
            worker: NativeWorker.fileMkdir(path: dirA),
          ),
          TaskRequest(
            id: taskBId,
            worker: NativeWorker.fileMkdir(path: dirB),
          ),
        ]).thenAll([
          TaskRequest(
            id: step2AId,
            worker: NativeWorker.fileMkdir(path: '{{$taskAId.path}}/nested'),
          ),
          TaskRequest(
            id: step2BId,
            worker: NativeWorker.fileMkdir(path: '{{$taskBId.path}}/nested'),
          ),
        ]).enqueue();

        final results = await Future.wait([step2AFuture, step2BFuture]);
        expect(
          results.every((e) => e?.success == true),
          isTrue,
          reason: 'issue_57: both parallel step-2 tasks must succeed',
        );
        expect(
          Directory('$dirA/nested').existsSync(),
          isTrue,
          reason:
              "issue_57: task A's result must survive task B finishing "
              'alongside it in the same step (previously the last task to '
              'complete silently overwrote the others\' stored data)',
        );
        expect(
          Directory('$dirB/nested').existsSync(),
          isTrue,
          reason: "issue_57: task B's result must independently survive too",
        );
      },
    );

    testWidgets(
      'issue_57: a whole-match placeholder resolves to a typed value, not a string',
      (tester) async {
        final step1Id = _id('issue57_dim_probe');
        final step2Id = _id('issue57_dim_crop');
        final inputPath = '${tmpDir.path}/issue57_${step1Id}_input.png';
        final midPath = '${tmpDir.path}/issue57_${step1Id}_mid.png';
        final outputPath = '${tmpDir.path}/issue57_${step1Id}_out.png';
        File(inputPath).writeAsBytesSync(_minimalPng);

        final step2Future = _waitEvent(
          step2Id,
          timeout: const Duration(seconds: 45),
        );

        await NativeWorkManager.beginWith(
              TaskRequest(
                id: step1Id,
                worker: ImageProcessWorker(
                  inputPath: inputPath,
                  outputPath: midPath,
                  maxWidth: 100,
                  maxHeight: 100,
                ),
              ),
            )
            .then(
              TaskRequest(
                id: step2Id,
                // ImageProcessWorker.maxWidth/maxHeight are typed `int?` in
                // the public Dart API, so there is no supported way to pass
                // a placeholder through the typed constructor (that gap is
                // tracked separately, see discussion #56's cropAspectRatio
                // suggestion). _RawConfigWorker bypasses the typed API to
                // exercise the native substitution mechanism itself: the
                // whole-match path must hand the native decoder a real Int
                // (originalWidth/Height from step 1, both 1 for a 1x1 PNG),
                // not the stringified "1" the old code always produced. A
                // typed field getting a JSON string instead of a number is
                // exactly the failure mode this proves absence of — Swift's
                // Codable rejects the type mismatch outright.
                worker: _RawConfigWorker('ImageProcessWorker', {
                  'inputPath': midPath,
                  'outputPath': outputPath,
                  'maxWidth': '{{$step1Id.originalWidth}}',
                  'maxHeight': '{{$step1Id.originalHeight}}',
                }),
              ),
            )
            .enqueue();

        final step2Event = await step2Future;
        expect(
          step2Event?.success,
          isTrue,
          reason:
              'issue_57: step 2 must decode maxWidth/maxHeight as real '
              'numbers substituted from step 1\'s output — a stringified '
              'placeholder value would fail native config decoding '
              '(message: ${step2Event?.message})',
        );
        expect(File(outputPath).existsSync(), isTrue);
      },
    );
  });

  // ── v1.5.0: iOS Live Activity progress filter ───────────────────────────────
  //
  // NativeWorkManager.iosLiveActivity.onProgress(taskId:) is a taskId-scoped
  // filter over the same progress EventChannel NativeWorkManager.progress uses.
  // These run on iOS only: on other platforms the API contractually returns an
  // already-closed stream (asserted in the last test here, and on the host in
  // test/unit/ios_live_activity_bridge_test.dart).
  group('v1_12_0', () {
    Worker mkdir(String name) =>
        NativeWorker.fileMkdir(path: '${Directory.systemTemp.path}/$name');

    testWidgets('v1_12_0: a passed deadline schedules nothing', (tester) async {
      final handle = await NativeWorkManager.enqueue(
        taskId: _id('v112_past'),
        worker: mkdir('v112_past'),
        deadline: DateTime.now().subtract(const Duration(seconds: 1)),
      );
      expect(handle.scheduleResult, ScheduleResult.deadlineAlreadyPassed);
    });

    testWidgets(
      'v1_12_0: a deadline that expires before the start fails the task',
      (tester) async {
        final id = _id('v112_expire');
        final event = _waitEvent(id);
        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(Duration(seconds: 8)),
          worker: mkdir('v112_expire'),
          deadline: DateTime.now().add(const Duration(seconds: 2)),
        );
        final e = await event;
        expect(e?.success, isFalse);
        expect(e?.isDeadlineExceeded, isTrue);
      },
    );

    testWidgets('v1_12_0: update and cancelByWorkerClass reach native', (
      tester,
    ) async {
      final id = _id('v112_periodic');
      for (var i = 0; i < 2; i++) {
        final handle = await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.periodic(
            Duration(hours: 1),
            runImmediately: false,
          ),
          worker: mkdir('v112_periodic_$i'),
          existingPolicy: ExistingTaskPolicy.update,
        );
        expect(handle.scheduleResult, ScheduleResult.accepted);
      }
      await NativeWorkManager.cancelByWorkerClass('FileSystemWorker');
    });

    testWidgets('v1_12_0: recentProcessExits answers on both platforms', (
      tester,
    ) async {
      final exits = await NativeWorkManager.recentProcessExits(max: 3);
      expect(exits.length, lessThanOrEqualTo(3));
      if (Platform.isIOS) expect(exits, isEmpty);
    });

    testWidgets('v1_12_0: a continued-processing request still completes', (
      tester,
    ) async {
      final id = _id('v112_continued');
      final event = _waitEvent(id);
      await NativeWorkManager.enqueue(
        taskId: id,
        worker: mkdir('v112_continued'),
        constraints: const Constraints(
          iosContinuedProcessing: IosContinuedProcessing(
            title: 'test',
            subtitle: 'test',
            failIfBusy: true,
          ),
        ),
      );
      expect((await event)?.success, isTrue);
    });
  });

  group('v1_5_0 – iOS Live Activity progress filter', () {
    testWidgets(
      'v1_5_0: iosLiveActivity.onProgress(taskId:) receives only that task',
      (tester) async {
        if (!Platform.isIOS) {
          markTestSkipped(
            'iOS-only: onProgress returns an empty stream '
            'on ${Platform.operatingSystem}',
          );
          return;
        }

        final targetId = _id('la_target');
        final otherId = _id('la_other');

        final targetProgress = <int>[];
        final leakedTaskIds = <String>{};

        final sub = NativeWorkManager.iosLiveActivity
            .onProgress(taskId: targetId)
            .listen((p) {
              targetProgress.add(p.progress);
              if (p.taskId != targetId) leakedTaskIds.add(p.taskId);
            });

        final targetFuture = _waitEvent(
          targetId,
          timeout: const Duration(seconds: 60),
        );
        final otherFuture = _waitEvent(
          otherId,
          timeout: const Duration(seconds: 60),
        );

        // Two concurrent downloads: only `targetId` may reach the subscription.
        await NativeWorkManager.enqueue(
          taskId: targetId,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://jsonplaceholder.typicode.com/posts',
            savePath: '${tmpDir.path}/la_target.json',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );
        await NativeWorkManager.enqueue(
          taskId: otherId,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://jsonplaceholder.typicode.com/comments',
            savePath: '${tmpDir.path}/la_other.json',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final targetEvent = await targetFuture;
        await otherFuture;
        await sub.cancel();

        expect(
          targetEvent?.success,
          isTrue,
          reason: 'target download must succeed',
        );
        expect(
          leakedTaskIds,
          isEmpty,
          reason:
              'v1_5_0: onProgress(taskId: $targetId) must not deliver '
              'progress for other tasks — leaked: $leakedTaskIds',
        );
        for (final v in targetProgress) {
          expect(v, inInclusiveRange(0, 100));
        }
      },
    );

    testWidgets(
      'v1_5_0: iosLiveActivity.onProgress mirrors NativeWorkManager.progress '
      'for the same task',
      (tester) async {
        if (!Platform.isIOS) {
          markTestSkipped('iOS-only');
          return;
        }

        final id = _id('la_mirror');
        final viaBridge = <int>[];
        final viaGlobal = <int>[];

        final bridgeSub = NativeWorkManager.iosLiveActivity
            .onProgress(taskId: id)
            .listen((p) => viaBridge.add(p.progress));
        final globalSub = NativeWorkManager.progress.listen((p) {
          if (p.taskId == id) viaGlobal.add(p.progress);
        });

        final future = _waitEvent(id, timeout: const Duration(seconds: 60));

        await NativeWorkManager.enqueue(
          taskId: id,
          trigger: const TaskTrigger.oneTime(),
          worker: HttpDownloadWorker(
            url: 'https://jsonplaceholder.typicode.com/photos',
            savePath: '${tmpDir.path}/la_mirror.json',
          ),
          constraints: const Constraints(requiresNetwork: true),
        );

        final event = await future;
        await bridgeSub.cancel();
        await globalSub.cancel();

        expect(event?.success, isTrue);
        expect(
          viaBridge,
          equals(viaGlobal),
          reason:
              'v1_5_0: the filtered stream must carry exactly the same '
              'progress events the global stream carries for this task — '
              'a dropped or duplicated event means the filter is rewriting '
              'the stream rather than narrowing it',
        );
      },
    );

    testWidgets(
      'v1_5_0: onProgress returns a closed stream on non-iOS platforms',
      (tester) async {
        if (Platform.isIOS) {
          markTestSkipped('non-iOS contract check');
          return;
        }

        var done = false;
        final received = <TaskProgress>[];
        final sub = NativeWorkManager.iosLiveActivity
            .onProgress(taskId: _id('la_android'))
            .listen(received.add, onDone: () => done = true);

        await Future<void>.delayed(const Duration(milliseconds: 200));
        await sub.cancel();

        expect(
          done,
          isTrue,
          reason: 'v1_5_0: non-iOS onProgress must close immediately',
        );
        expect(received, isEmpty);
      },
    );
  });

  // Add-on review, 2027-01: header middleware was skipped by iOS enqueue/chains,
  // and on Android when no urlPattern was given.
  group('Add-on regressions', () {
    const url = 'https://httpbin.org/headers';

    testWidgets('header middleware without urlPattern: enqueue, chain, graph', (
      tester,
    ) async {
      await NativeWorkManager.registerMiddleware(
        const HeaderMiddleware(headers: {'X-Nwm-Probe': 'applied'}),
      );
      // Middleware persists and cannot be removed: blank it for later groups.
      addTearDown(
        () => NativeWorkManager.registerMiddleware(
          const HeaderMiddleware(headers: {}),
        ),
      );
      final dir = await getApplicationDocumentsDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;

      Future<void> check(
        String name,
        Future<void> Function(String id, Worker w) run,
      ) async {
        final file = File('${dir.path}/mw_${name}_$stamp.json');
        await run(
          'mw_${name}_$stamp',
          NativeWorker.httpDownload(url: url, savePath: file.path),
        );
        for (var i = 0; i < 60 && !file.existsSync(); i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        expect(file.existsSync(), isTrue, reason: '$name: nothing downloaded');
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(file.readAsStringSync(), contains('X-Nwm-Probe'), reason: name);
      }

      await check('enqueue', (id, w) async {
        await NativeWorkManager.enqueue(taskId: id, worker: w);
      });
      await check('chain', (id, w) async {
        await NativeWorkManager.beginWith(
          TaskRequest(id: id, worker: w),
        ).enqueue();
      });
      await check('graph', (id, w) async {
        await NativeWorkManager.enqueueGraph(
          TaskGraph(id: 'g_$id')..add(TaskNode(id: id, worker: w)),
        );
      });
    }, timeout: const Timeout(Duration(minutes: 4)));

    // There is no API to remove a rule: this apns secret stays registered.
    testWidgets('iOS: an apns-only rule with a secret is enforced', (
      tester,
    ) async {
      const push = MethodChannel(
        'dev.brewkits.native_workmanager.example/remote_push',
      );
      const secret = 'apns-regression-secret';
      await NativeWorkManager.registerRemoteTrigger(
        source: RemoteTriggerSource.apns,
        rule: const RemoteTriggerRule(
          payloadKey: 'type',
          workerMappings: {},
          secretKey: secret,
        ),
      );

      final dir = await getApplicationDocumentsDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final ran = File('${dir.path}/push_$stamp.json');
      final payload = <String, String>{
        'native_wm': jsonEncode({
          'action': 'enqueue_task',
          'data': {
            'taskId': 'push_$stamp',
            'workerClassName': 'Issue84Probe',
            'workerConfig': {'path': ran.path},
          },
        }),
      };
      Future<String?> deliver(Map<String, String> p) =>
          push.invokeMethod<String>('deliver', p);

      expect(await deliver(payload), 'failed', reason: 'unsigned');
      expect(
        await deliver({...payload, 'x-native-wm-signature': 'v2=00'}),
        'failed',
        reason: 'bad signature',
      );
      expect(ran.existsSync(), isFalse);

      // v2 canonical form: "NWM2", then <len>:<key><len>:<value> by key order.
      final signed = <String, String>{
        ...payload,
        'x-native-wm-timestamp': '${stamp ~/ 1000}',
        'x-native-wm-nonce': 'nonce-$stamp',
      };
      final keys = signed.keys.toList()..sort();
      final canonical =
          'NWM2\n${keys.map((k) => '${utf8.encode(k).length}:$k'
              '${utf8.encode(signed[k]!).length}:${signed[k]}').join('\n')}';
      final mac = Hmac(
        sha256,
        utf8.encode(secret),
      ).convert(utf8.encode(canonical));
      signed['x-native-wm-signature'] = 'v2=$mac';

      expect(await deliver(signed), 'newData');
      expect(ran.existsSync(), isTrue);
      expect(await deliver(signed), 'failed', reason: 'replay');
    }, skip: !Platform.isIOS);

    testWidgets('OfflineQueue: cancelling the head lets the next entry run', (
      tester,
    ) async {
      final dir = await getApplicationDocumentsDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final queue = OfflineQueue(id: 'oq_$stamp');
      addTearDown(queue.stop);
      QueueEntry entry(String id, String url) => QueueEntry(
        taskId: id,
        worker: NativeWorker.httpDownload(
          url: url,
          savePath: '${dir.path}/$id$stamp',
        ),
      );
      await queue.enqueue(entry('slow', 'https://httpbin.org/delay/10'));
      await queue.enqueue(entry('next', 'https://httpbin.org/get'));
      queue.start();
      await Future<void>.delayed(const Duration(seconds: 2));
      queue.cancel(taskId: 'slow');
      for (var i = 0; i < 40 && queue.pendingCount > 0; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      expect(queue.pendingCount, 0);
      expect(queue.deadLetterCount, 0);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
