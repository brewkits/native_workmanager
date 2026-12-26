// Manual demo of the 1.12.0 APIs.
// Run: flutter build ios --profile -t lib/platform_2026_demo.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:native_workmanager/native_workmanager.dart';

/// Ticks once a second for `seconds`, reporting progress.
@pragma('vm:entry-point')
Future<bool> platform2026Ticker(Map<String, dynamic>? input) async {
  final taskId = input?['__taskId'] as String?;
  final seconds = input?['seconds'] as int? ?? 90;
  for (var i = 1; i <= seconds; i++) {
    if (await NativeWorkManager.isTaskCancelled(taskId ?? '')) return false;
    await Future<void>.delayed(const Duration(seconds: 1));
    await NativeWorkManager.reportDartWorkerProgress(
      taskId: taskId,
      progress: i * 100 ~/ seconds,
      message: '$i/$seconds s',
    );
  }
  return true;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await NativeWorkManager.initialize(
    dartWorkers: {'ticker': platform2026Ticker},
  );
  runApp(const MaterialApp(home: DemoPage()));
}

class DemoPage extends StatefulWidget {
  const DemoPage({super.key});
  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  static const _longId = 'demo_continued';
  final _log = <String>[];
  final _subs = <StreamSubscription<Object?>>[];

  @override
  void initState() {
    super.initState();
    _subs.add(
      NativeWorkManager.events.listen((e) {
        if (!e.isStarted) {
          _add('event ${e.taskId}: success=${e.success} ${e.message ?? ''}');
        }
      }),
    );
    _subs.add(
      NativeWorkManager.progress.listen((p) {
        if (p.progress % 10 == 0) _add('progress ${p.taskId}: ${p.progress}%');
      }),
    );
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }

  void _add(String line) {
    final time = DateTime.now().toIso8601String().substring(11, 19);
    debugPrint('DEMO $time $line');
    if (mounted) setState(() => _log.insert(0, '$time  $line'));
  }

  Future<void> _run(String name, Future<Object?> Function() action) async {
    try {
      final result = await action();
      _add('$name -> ${result ?? 'ok'}');
    } catch (e) {
      _add('$name threw $e');
    }
  }

  DartWorker _ticker(int seconds) => DartWorker(
    callbackId: 'ticker',
    input: {'seconds': seconds},
    timeoutMs: (seconds + 60) * 1000,
  );

  @override
  Widget build(BuildContext context) {
    final actions = <String, Future<Object?> Function()>{
      'Continued task (90 s)': () async => (await NativeWorkManager.enqueue(
        taskId: _longId,
        worker: _ticker(90),
        constraints: const Constraints(
          iosContinuedProcessing: IosContinuedProcessing(
            title: 'Exporting demo',
            subtitle: 'native_workmanager 1.12.0',
            failIfBusy: true,
          ),
        ),
      )).scheduleResult.name,
      'Cancel it': () => NativeWorkManager.cancel(taskId: _longId),
      'Deadline already passed': () async => (await NativeWorkManager.enqueue(
        taskId: 'demo_deadline',
        worker: _ticker(3),
        deadline: DateTime.now().subtract(const Duration(seconds: 1)),
      )).scheduleResult.name,
      'Periodic update': () async => (await NativeWorkManager.enqueue(
        taskId: 'demo_periodic',
        trigger: const TaskTrigger.periodic(Duration(hours: 1)),
        worker: _ticker(3),
        existingPolicy: ExistingTaskPolicy.update,
      )).scheduleResult.name,
      'Cancel all DartWorkers': () =>
          NativeWorkManager.cancelByWorkerClass('DartCallbackWorker'),
      'Process exits': () async {
        final exits = await NativeWorkManager.recentProcessExits(max: 3);
        return '${exits.length} record(s) $exits';
      },
    };
    return Scaffold(
      appBar: AppBar(title: const Text('1.12.0 demo')),
      body: Column(
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final a in actions.entries)
                FilledButton(
                  onPressed: () => _run(a.key, a.value),
                  child: Text(a.key),
                ),
            ],
          ),
          const Divider(),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(8),
              children: [for (final l in _log) Text(l)],
            ),
          ),
        ],
      ),
    );
  }
}
