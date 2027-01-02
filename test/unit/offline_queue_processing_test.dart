import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_workmanager/native_workmanager.dart';
import 'package:native_workmanager/src/method_channel.dart';
import 'package:native_workmanager/src/platform_interface.dart';

class _Platform extends MethodChannelNativeWorkManager {
  final eventsController = StreamController<TaskEvent>.broadcast(sync: true);
  final enqueued = <String>[];
  final cancelled = <String>[];
  TaskStatus? status = TaskStatus.pending;
  bool statusThrows = false;

  /// Runs inside enqueue, before it returns.
  void Function(String taskId)? onEnqueue;

  @override
  Stream<TaskEvent> get events => eventsController.stream;

  @override
  Stream<TaskProgress> get progress => const Stream.empty();

  @override
  Future<void> initialize({
    int? callbackHandle,
    bool debugMode = false,
    int maxConcurrentTasks = 4,
    int diskSpaceBufferMB = 20,
    int cleanupAfterDays = 30,
    bool enforceHttps = false,
    bool blockPrivateIPs = false,
    bool registerPlugins = false,
  }) async {}

  @override
  Future<ScheduleResult> enqueue({
    required String taskId,
    required TaskTrigger trigger,
    required Worker worker,
    Constraints constraints = const Constraints(),
    ExistingTaskPolicy existingPolicy = ExistingTaskPolicy.replace,
    String? tag,
    DateTime? deadline,
  }) async {
    expect(constraints.maxRetries, 0, reason: 'the queue owns retries');
    enqueued.add(taskId);
    onEnqueue?.call(taskId);
    return ScheduleResult.accepted;
  }

  @override
  Future<TaskStatus?> getTaskStatus({required String taskId}) async =>
      statusThrows ? throw StateError('channel') : status;

  @override
  Future<void> cancel({required String taskId}) async => cancelled.add(taskId);

  void finish(String taskId, {bool success = true}) => eventsController.add(
      TaskEvent(taskId: taskId, success: success, timestamp: DateTime.now()));
}

QueueEntry _entry(String id) => QueueEntry(
    taskId: id, worker: NativeWorker.httpSync(url: 'https://example.com'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void run(void Function(FakeAsync, _Platform, OfflineQueue) body) {
    fakeAsync((async) {
      final platform = _Platform();
      NativeWorkManagerPlatform.instance = platform;
      NativeWorkManager.initialize();
      async.flushMicrotasks();
      final queue = OfflineQueue(id: 'q')..start();
      body(async, platform, queue);
      queue.stop();
    });
  }

  test('offline for hours: one native task, no retry used', () {
    run((async, platform, queue) {
      queue.enqueue(_entry('a'));
      async.elapse(const Duration(hours: 30));
      expect(platform.enqueued, ['q__a__0']);
      platform.finish('q__a__0');
      async.flushMicrotasks();
      expect(queue.pendingCount, 0);
      expect(queue.deadLetterCount, 0);
    });
  });

  test('completion event missed: the task status settles it', () {
    run((async, platform, queue) {
      queue.enqueue(_entry('a'));
      platform.status = TaskStatus.completed;
      async.elapse(const Duration(hours: 1, seconds: 1));
      expect(queue.pendingCount, 0);
      expect(platform.enqueued, hasLength(1));
    });
  });

  test('task gone: submitted again under the same id', () {
    run((async, platform, queue) {
      platform.status = null;
      queue.enqueue(_entry('a'));
      async.elapse(const Duration(hours: 1, seconds: 1));
      expect(platform.enqueued, ['q__a__0', 'q__a__0']);
    });
  });

  test('status query fails: keep waiting, do not replace the task', () {
    run((async, platform, queue) {
      platform.statusThrows = true;
      queue.enqueue(_entry('a'));
      async.elapse(const Duration(hours: 3));
      expect(platform.enqueued, ['q__a__0']);
    });
  });

  test('a task that finishes before enqueue returns is not missed', () {
    run((async, platform, queue) {
      platform.onEnqueue = platform.finish;
      queue.enqueue(_entry('a'));
      async.flushMicrotasks();
      expect(queue.pendingCount, 0);
    });
  });

  test('cancelling the running entry starts the next one at once', () {
    run((async, platform, queue) {
      queue.enqueue(_entry('first'));
      queue.enqueue(_entry('second'));
      async.flushMicrotasks();
      queue.cancel(taskId: 'first');
      async.flushMicrotasks();
      expect(platform.enqueued, ['q__first__0', 'q__second__0']);
      expect(platform.cancelled, contains('q__first__0'));
    });
  });

  test('cancel during backoff: the entry is not enqueued again', () {
    run((async, platform, queue) {
      queue.enqueue(_entry('first'));
      queue.enqueue(_entry('second'));
      async.flushMicrotasks();
      platform.finish('q__first__0', success: false);
      async.flushMicrotasks();
      queue.cancel(taskId: 'first');
      async.flushMicrotasks();
      expect(platform.enqueued, ['q__first__0', 'q__second__0']);
    });
  });

  test('cancel while enqueue is in progress cancels the native task', () {
    run((async, platform, queue) {
      platform.onEnqueue = (_) {
        platform.onEnqueue = null;
        queue.cancel(taskId: 'first');
      };
      queue.enqueue(_entry('first'));
      async.flushMicrotasks();
      expect(platform.cancelled.last, 'q__first__0');
      expect(queue.pendingCount, 0);
    });
  });
}
