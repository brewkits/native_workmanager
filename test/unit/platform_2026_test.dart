import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_workmanager/native_workmanager.dart';

/// 1.12.0: Android 17 process-exit diagnostics and iOS 26 continued
/// processing — the Dart side of both.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.brewkits/native_workmanager');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('recentProcessExits', () {
    test('reads the Android map, memory limiter included', () async {
      Object? sentArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'recentProcessExits') return null;
        sentArgs = call.arguments;
        return [
          {
            'timestampMs': 1766700000000,
            'reasonCode': 17,
            'reason': 'memoryLimiter',
            'description': null,
            'importance': 400,
            'pssKb': 1000,
            'rssKb': 412000,
            'processName': 'com.example',
            'isMemoryLimiter': true,
          },
          {
            'timestampMs': 1766600000000,
            'reasonCode': 13,
            'reason': 'other',
            'description': 'MemoryLimiter:AnonSwap',
            'isMemoryLimiter': true,
          },
          {'timestampMs': 1766500000000, 'reasonCode': 4, 'reason': 'crash'},
        ];
      });

      final exits = await NativeWorkManager.recentProcessExits(max: 3);
      expect(sentArgs, {'max': 3});
      expect(exits, hasLength(3));
      expect(exits[0].isMemoryLimiter, isTrue);
      expect(exits[0].rssKb, 412000);
      expect(exits[0].timestamp,
          DateTime.fromMillisecondsSinceEpoch(1766700000000));
      expect(exits[1].isMemoryKill, isTrue);
      expect(exits[2].isMemoryKill, isFalse);
      expect(exits[2].reason, 'crash');
    });

    test('max is clamped to 1..50', () async {
      Object? sentArgs;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        sentArgs = call.arguments;
        return <Object?>[];
      });
      await NativeWorkManager.recentProcessExits(max: 500);
      expect(sentArgs, {'max': 50});
    });

    test('a platform that answers null gives an empty list', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
      expect(await NativeWorkManager.recentProcessExits(), isEmpty);
    });
  });

  group('IosContinuedProcessing', () {
    const options = IosContinuedProcessing(
      title: 'Exporting video',
      subtitle: 'holiday.mov',
      failIfBusy: true,
    );

    test('goes over the wire under constraints.continuedProcessing', () {
      final map = const Constraints(iosContinuedProcessing: options).toMap();
      expect(map['continuedProcessing'], {
        'title': 'Exporting video',
        'subtitle': 'holiday.mov',
        'failIfBusy': true,
      });
      expect(const Constraints().toMap().containsKey('continuedProcessing'),
          isFalse);
    });

    test('round-trips through Constraints.fromMap and copyWith', () {
      const c = Constraints(iosContinuedProcessing: options);
      expect(Constraints.fromMap(c.toMap()), c);
      expect(const Constraints().copyWith(iosContinuedProcessing: options), c);
      expect(c == const Constraints(), isFalse);
    });
  });
}
