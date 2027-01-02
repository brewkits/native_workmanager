import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_workmanager/native_workmanager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('registerRemoteTrigger forwards rejectUnsignedCommands', () async {
    const channel = MethodChannel('dev.brewkits/native_workmanager');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    await NativeWorkManager.initialize();

    await NativeWorkManager.registerRemoteTrigger(
      source: RemoteTriggerSource.apns,
      rule: const RemoteTriggerRule(
        payloadKey: 'type',
        workerMappings: {},
        rejectUnsignedCommands: true,
      ),
    );

    final args = calls
        .singleWhere((c) => c.method == 'registerRemoteTrigger')
        .arguments as Map;
    expect((args['rule'] as Map)['rejectUnsignedCommands'], isTrue);
  });
}
