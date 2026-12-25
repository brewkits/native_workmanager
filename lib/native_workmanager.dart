/// Native background task manager for Flutter.
///
/// Zero Flutter Engine overhead. Built on Kotlin Multiplatform.
///
/// ## Quick Start
///
/// ```dart
/// import 'package:native_workmanager/native_workmanager.dart';
///
/// void main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///   await NativeWorkManager.initialize();
///   runApp(MyApp());
/// }
///
/// // Schedule a periodic sync
/// await NativeWorkManager.enqueue(
///   taskId: 'sync',
///   trigger: TaskTrigger.periodic(Duration(hours: 1)),
///   worker: NativeWorker.httpSync(url: 'https://api.example.com/sync'),
///   constraints: Constraints.networkRequired,
/// );
/// ```
///
/// ## Features
///
/// - **Native Workers**: Run background tasks without booting a Flutter Engine at all
/// - **Task Chains**: Complex workflows (A → B → C)
/// - **Auto iOS Config**: Reads Info.plist automatically
/// - **Built-in Workers**: HTTP (request, upload, download, sync), Files (compress, decompress,
///   file system, shared storage), Image processing, Cryptography (hash, encrypt, decrypt),
///   PDF (merge, compress, images-to-PDF), WebSocket (Android)
///
/// See [NativeWorkManager] for full documentation.
library;

export 'src/battery_restriction.dart';
export 'src/process_exit.dart';
export 'src/constraints.dart';
export 'src/foreground_notification_config.dart';
export 'src/ios_continued_processing.dart';
export 'src/task_id.dart';
export 'src/enqueue_request.dart';
export 'src/events.dart';
export 'src/ios_live_activity_bridge.dart';
export 'src/native_work_manager.dart' hide executionIdZoneKey;
export 'src/observability.dart';
export 'src/offline_queue.dart';
export 'src/middleware.dart';
export 'src/remote_trigger.dart';
export 'src/performance/performance_monitor.dart';
export 'src/task_chain.dart';
export 'src/task_graph.dart';
export 'src/task_handler.dart';
export 'src/task_trigger.dart';
export 'src/widgets/task_progress_widgets.dart';
export 'src/worker.dart';
export 'src/worker_results.dart';
export 'src/worker_callback_generator_annotation.dart';
