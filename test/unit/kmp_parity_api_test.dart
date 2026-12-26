import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_workmanager/native_workmanager.dart';
import 'package:native_workmanager/testing.dart';

/// 1.12.0: the kmpworkmanager 3.4.0 surface this plugin now exposes —
/// per-task `deadline`, `ExistingTaskPolicy.update` and `cancelByWorkerClass`.
///
/// These are host-side checks of what Dart sends and how it reads the answer.
/// What each platform does with it needs the device groups.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dev.brewkits/native_workmanager');
  final calls = <MethodCall>[];
  String enqueueAnswer = 'ACCEPTED';

  setUp(() async {
    calls.clear();
    enqueueAnswer = 'ACCEPTED';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'initialize') return true;
      if (call.method == 'enqueue') return enqueueAnswer;
      return null;
    });
    await NativeWorkManager.initialize();
    calls.clear();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Map<Object?, Object?> enqueueArgs() =>
      calls.singleWhere((c) => c.method == 'enqueue').arguments
          as Map<Object?, Object?>;

  final worker = NativeWorker.httpRequest(url: 'https://example.com');

  group('deadline', () {
    test('a future deadline is sent as deadlineMs', () async {
      final deadline = DateTime.now().add(const Duration(hours: 1));
      final handler = await NativeWorkManager.enqueue(
        taskId: 'dl-1',
        worker: worker,
        deadline: deadline,
      );
      expect(handler.scheduleResult, ScheduleResult.accepted);
      expect(enqueueArgs()['deadlineMs'], deadline.millisecondsSinceEpoch);
    });

    test('no deadline sends no deadlineMs key', () async {
      await NativeWorkManager.enqueue(taskId: 'dl-2', worker: worker);
      expect(enqueueArgs().containsKey('deadlineMs'), isFalse);
    });

    test('a passed deadline schedules nothing', () async {
      final handler = await NativeWorkManager.enqueue(
        taskId: 'dl-3',
        worker: worker,
        deadline: DateTime.now().subtract(const Duration(seconds: 1)),
      );
      expect(handler.scheduleResult, ScheduleResult.deadlineAlreadyPassed);
      expect(calls.where((c) => c.method == 'enqueue'), isEmpty);
    });

    test('is rejected with a periodic trigger', () {
      expect(
        () => NativeWorkManager.enqueue(
          taskId: 'dl-4',
          trigger: TaskTrigger.periodic(const Duration(hours: 1)),
          worker: worker,
          deadline: DateTime.now().add(const Duration(hours: 2)),
        ),
        throwsArgumentError,
      );
    });

    test('native DEADLINE_ALREADY_PASSED is no longer read as accepted',
        () async {
      enqueueAnswer = 'DEADLINE_ALREADY_PASSED';
      final handler = await NativeWorkManager.enqueue(
        taskId: 'dl-5',
        worker: worker,
        deadline: DateTime.now().add(const Duration(milliseconds: 50)),
      );
      expect(handler.scheduleResult, ScheduleResult.deadlineAlreadyPassed);
    });

    test('TaskEvent.isDeadlineExceeded reads the shared message prefix', () {
      final skipped = TaskEvent(
        taskId: 't',
        success: false,
        message: 'Deadline exceeded by 1200ms — task skipped',
        timestamp: DateTime.now(),
      );
      final otherFailure = TaskEvent(
        taskId: 't',
        success: false,
        message: 'HTTP 500',
        timestamp: DateTime.now(),
      );
      expect(skipped.isDeadlineExceeded, isTrue);
      expect(otherFailure.isDeadlineExceeded, isFalse);
    });
  });

  test('ExistingTaskPolicy.update goes over the wire as "update"', () async {
    await NativeWorkManager.enqueue(
      taskId: 'up-1',
      trigger: TaskTrigger.periodic(const Duration(hours: 1)),
      worker: worker,
      existingPolicy: ExistingTaskPolicy.update,
    );
    expect(enqueueArgs()['existingPolicy'], 'update');
  });

  group('cancelByWorkerClass', () {
    test('sends the class name', () async {
      await NativeWorkManager.cancelByWorkerClass('HttpUploadWorker');
      final call = calls.singleWhere((c) => c.method == 'cancelByWorkerClass');
      expect(call.arguments, {'workerClassName': 'HttpUploadWorker'});
    });

    test('rejects an empty name', () {
      expect(() => NativeWorkManager.cancelByWorkerClass(' '),
          throwsArgumentError);
    });
  });

  test('FakeWorkManager records deadline and cancelByWorkerClass', () async {
    final fake = FakeWorkManager();
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    await fake.enqueue(
      taskId: 'f-1',
      trigger: const TaskTrigger.oneTime(),
      worker: worker,
      deadline: deadline,
    );
    await fake.cancelByWorkerClass('DartCallbackWorker');
    expect(fake.enqueued.single.deadline, deadline);
    expect(fake.cancelledWorkerClasses, ['DartCallbackWorker']);
  });
}
