import 'dart:async';
import 'dart:convert';
import 'dart:ui';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'battery_restriction.dart';
import 'constraints.dart';
import 'enqueue_request.dart';
import 'events.dart';
import 'observability.dart';
import 'platform_interface.dart';
import 'process_exit.dart';
import 'remote_trigger.dart';
import 'middleware.dart';
import 'task_chain.dart';
import 'task_graph.dart';
import 'task_handler.dart';
import 'task_trigger.dart';

import 'ios_live_activity_bridge.dart';
import 'worker.dart';

/// Main entry point for scheduling native background tasks.
///
/// NativeWorkManager provides a unified API for scheduling background tasks
/// on both Android and iOS. It uses Kotlin Multiplatform (KMP) under the hood
/// for native performance.
///
/// ## 🛡️ The Pure 10 Architecture
///
/// This library is built on the **"Pure Native"** principle — utilizing 100%
/// platform-native APIs without third-party dependencies.
///
/// - **Reliability (10/10)**: **Native Watchdog** automatically recovers tasks
///   stuck in 'running' state after an app crash or system reboot.
/// - **Persistence (10/10)**: Uses **Atomic File Writing** (iOS) and
///   **SQLite WAL Mode** (Android) to guarantee data integrity.
/// - **Privacy (10/10)**: **Sensitive Data Redaction** recursively strips
///   tokens, passwords, and cookies before persisting tasks to disk.
/// - **Performance (10/10)**: **Zero Flutter Engine overhead** for native workers,
///   consuming ~2MB RAM vs ~50MB for traditional plugins.
///
/// ## Quick Start
///
/// ```dart
/// void main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///   // Initialize with optional cleanup and concurrency settings
///   await NativeWorkManager.initialize(
///     maxConcurrentTasks: 4,
///     cleanupAfterDays: 7,
///   );
///   runApp(MyApp());
/// }
///
/// // Schedule a secure periodic sync
/// await NativeWorkManager.enqueue(
///   taskId: 'daily-sync',
///   trigger: TaskTrigger.periodic(Duration(hours: 24)),
///   worker: NativeWorker.httpSync(
///     url: 'https://api.example.com/sync',
///     headers: {'Authorization': 'Bearer $token'}, // Auto-redacted in store!
///   ),
///   constraints: Constraints.networkRequired,
/// );
/// ```
///
/// ## Execution Modes
///
/// ### 🚀 Mode 1: Native Workers (Recommended)
/// Runs directly in Kotlin (Android) or Swift (iOS).
/// **RAM Usage**: ~2MB per task.
/// **Startup Time**: <50ms.
///
/// ### 🧩 Mode 2: Dart Workers
/// Runs Dart code in a headless isolate.
/// **RAM Usage**: ~50MB per task.
/// **Startup Time**: 1000ms - 2000ms.
/// Includes **Isolate Caching**: The engine stays "warm" for 5 minutes after
/// completion to speed up consecutive tasks.
/// Resolves the timeout for a DartWorker callback from native-bridge args.
///
/// The native bridge forwards `args['timeoutMs']` (set from `DartWorker.timeoutMs`).
/// When absent — either because the user did not set `timeoutMs`, or because an
/// older native side has not been rebuilt — we fall back to 25 s, which leaves
/// a 5 s safety buffer within the iOS BGAppRefreshTask 30 s budget.
///
/// Issue #30 regression guard: a previous version hardcoded 25 s here, so the
/// user-supplied `DartWorker.timeoutMs` was silently ignored. Do **not** revert
/// to a hardcoded duration — extend this helper instead.
///
/// Used by both Dart callback paths:
///   * The headless-engine `_callbackDispatcher` (background / killed-app).
///   * The main method channel `_executeDartCallback` in
///     `MethodChannelNativeWorkManager` (foreground / simulator / test).
Duration resolveDispatcherTimeout(Map args) {
  const fallbackMs = 25000;
  final raw = args['timeoutMs'];
  // Accept only finite numeric values. `num.isFinite` rejects NaN and ±Infinity
  // (which would throw from `.toInt()`); the `is num` test rejects strings,
  // bools, lists, maps and nulls — all of which must fall back to the safe
  // default rather than crash the dispatcher.
  if (raw is num && raw.isFinite && raw > 0) {
    return Duration(milliseconds: raw.toInt());
  }
  return const Duration(milliseconds: fallbackMs);
}

/// Default budget for a [DartWorkerStoppedCallback] when the task did not set
/// [DartWorker.cancelGrace] (issue #75).
///
/// A notify-only task (`cancelGrace: null`) never has its engine torn down, so
/// nothing on the native side bounds its stop handler. Without a cap here a
/// wedged handler would hold the channel reply open indefinitely.
const Duration kDefaultStopHandlerBudget = Duration(seconds: 5);

/// How long a DartWorker's stop handler may run (issue #75).
///
/// Reads `cancelGraceMs` out of the forwarded args, exactly as
/// [resolveDispatcherTimeout] reads `timeoutMs` — the Dart API owns this value
/// and the native bridges only forward it, so nothing here may re-derive it
/// from a platform default.
///
/// `cancelGraceMs: 0` is meaningful and distinct from absent: it means "tear
/// down as soon as the handler returns", so the handler still gets the default
/// budget to return *in*. Only a missing or non-finite value falls back.
Duration resolveStopHandlerBudget(Map args) {
  final raw = args['cancelGraceMs'];
  if (raw is num && raw.isFinite && raw > 0) {
    return Duration(milliseconds: raw.toInt());
  }
  return kDefaultStopHandlerBudget;
}

/// Issue #72: Zone key `isTaskCancelled` uses to find the executionId of
/// whichever DartWorker invocation is currently running, without requiring
/// the app's callback to pass it explicitly. Bound by both the headless
/// isolate's `_callbackDispatcher` and, since the 2026-09-23 lib/ audit's
/// iOS-foreground fix, `method_channel.dart`'s `_executeDartCallback` — not
/// private, so that separate library can use the same key. Also used by unit
/// tests to simulate being inside a dispatched DartWorker callback's Zone
/// without going through the full dispatcher. Not part of the public API.
@internal
const Object executionIdZoneKey = #nativeWorkmanagerExecutionId;

/// Top-level callback dispatcher for background Dart execution.
///
/// This function is invoked by the native side when initializing
/// the Flutter Engine for Dart workers. It sets up the MethodChannel
/// and signals that Dart is ready to receive callback invocations.
///
/// DO NOT call this function directly - it's only for native side.
///
/// The @pragma annotation prevents the Dart compiler from tree-shaking
/// this function in release builds, which is critical for background execution.
@pragma('vm:entry-point')
Future<void> _callbackDispatcher() async {
  // Ensure Flutter binding is initialized
  WidgetsFlutterBinding.ensureInitialized();

  // Setup MethodChannel for receiving callback invocations
  const channel = MethodChannel('dev.brewkits/dart_worker_channel');

  // Signal that Dart is ready.
  // Await the invokeMethod call and handle errors explicitly — an unawaited future
  // would silently swallow any PlatformException, causing the native 10-second
  // timeout to fire and destroy the engine.
  await channel.invokeMethod<void>('dartReady').catchError((Object e) {
    developer.log('ERROR: dartReady signal failed: $e');
  });

  // Handle callback invocations
  channel.setMethodCallHandler((call) async {
    if (call.method == 'executeCallback') {
      // Guard against null arguments from native side.
      // null args indicates a platform channel protocol error or native
      // serialization failure — distinct from a worker with no input
      // (which arrives as args != null but args['input'] == null).
      final args = call.arguments as Map?;
      if (args == null) {
        developer.log(
          '[NativeWorkManager] CRITICAL: null arguments in executeCallback.\n'
          'This is a platform channel protocol error, not a worker failure.\n'
          'Check native logs (Logcat / Xcode console) for serialization errors.',
          level: 1000, // SHOUT — highest severity
        );
        return false;
      }

      // Extract callback handle and input
      // DART-005: Use num cast then toInt() to handle both int and int64 from native.
      final callbackId = args['callbackId'] as String? ?? '<unknown>';
      final callbackHandleRaw = args['callbackHandle'];
      final callbackHandle = callbackHandleRaw is int
          ? callbackHandleRaw
          : (callbackHandleRaw is num ? callbackHandleRaw.toInt() : null);
      if (callbackHandle == null) {
        developer.log(
            'ERROR in _callbackDispatcher: missing or invalid callbackHandle '
            '(got ${callbackHandleRaw.runtimeType})');
        return false;
      }
      final inputJson = args['input'] as String?;

      try {
        // Convert handle back to callback function
        final callbackInfo = PluginUtilities.getCallbackFromHandle(
          CallbackHandle.fromRawHandle(callbackHandle),
        );

        if (callbackInfo == null) {
          throw StateError(
            'Failed to resolve callback handle: $callbackHandle. '
            'Ensure the callback is a top-level or static function.',
          );
        }

        // Validate function signature before invoking.
        // Dart's `as` cast does not check function signatures at cast-time — it
        // only fails when the function is called, producing a cryptic TypeError.
        if (callbackInfo is! DartWorkerCallback) {
          throw StateError(
            'Callback handle $callbackHandle resolved to ${callbackInfo.runtimeType} '
            'but DartWorkerCallback (Future<bool> Function(Map<String, dynamic>?)) was expected. '
            'Ensure the registered function has the correct signature.',
          );
        }
        final callback = callbackInfo;

        // Parse input JSON if present
        Map<String, dynamic>? input;
        // Check if inputJson is literally the string "null" or empty, and treat it as no input
        if (inputJson != null && inputJson.isNotEmpty && inputJson != "null") {
          try {
            input = jsonDecode(inputJson) as Map<String, dynamic>;
          } catch (e) {
            throw FormatException(
              'Failed to parse callback input JSON: "$inputJson"',
              inputJson,
            );
          }
        }

        // Execute the callback with a hard timeout to prevent indefinite hangs.
        // The timeout is passed from the native side (which respects DartWorker.timeoutMs)
        // or defaults to 25s for iOS BGAppRefreshTask safety buffer (Issue #30).
        final timeoutDuration = resolveDispatcherTimeout(args);

        // Issue #72: bind this invocation's executionId (native-minted, so a
        // REPLACE'd/retried/periodic re-run of the same taskId gets a fresh
        // one) into a Zone around the callback call. isTaskCancelled() below
        // reads it back out of Zone.current so a callback's own poll always
        // resolves against the specific execution it's running inside of,
        // never a different execution that happens to share its taskId — the
        // whole point being neither instance can see the other's cancel mark.
        // Zone values propagate through every await/Future spawned inside
        // runZoned's callback, including overlapping concurrent invocations
        // in this same isolate, so this stays correct even when two
        // executions of one taskId are genuinely running at once.
        final executionId = input?['__executionId'] as String?;

        final result = await runZoned(
          () => callback(input).timeout(
            timeoutDuration,
            onTimeout: () {
              developer.log(
                '[NativeWorkManager] DartWorker callback "$callbackId" timed out '
                'after ${timeoutDuration.inSeconds} s. Consider:\n'
                '  • Passing a custom `timeoutMs` to DartWorker.\n'
                '  • Breaking the work into smaller tasks.\n'
                '  • Using Constraints(bgTaskType: BGTaskType.processing) for '
                'tasks that need up to 10 minutes (iOS).',
                level: 900,
              );
              return false;
            },
          ),
          zoneValues: {executionIdZoneKey: executionId},
        );

        // Return execution result to native side
        return result;
      } catch (e, stackTrace) {
        // Log error for debugging
        developer.log('ERROR in _callbackDispatcher: $e');
        developer.log('Stack trace: $stackTrace');

        // Return false to indicate failure
        return false;
      }
    }

    if (call.method == 'onTaskStopped') {
      // Issue #75. Headless-isolate twin of method_channel.dart's
      // 'onDartTaskStopped'. This isolate never ran initialize(), so there is
      // no onStoppedHandlers registry to look an id up in — native forwards the
      // handle instead, same as it does for the worker callback itself.
      final args = call.arguments as Map?;
      if (args == null) return null;

      final handleRaw = args['onStoppedHandle'];
      final handle = handleRaw is int
          ? handleRaw
          : (handleRaw is num ? handleRaw.toInt() : null);
      if (handle == null) {
        developer.log(
          '[NativeWorkManager] onTaskStopped without a usable onStoppedHandle '
          '(got ${handleRaw.runtimeType}) — nothing to notify.',
        );
        return null;
      }

      final inputJson = args['input'] as String?;
      Map<String, dynamic>? input;
      if (inputJson != null && inputJson.isNotEmpty && inputJson != 'null') {
        try {
          input = jsonDecode(inputJson) as Map<String, dynamic>;
        } catch (e) {
          developer.log(
            '[NativeWorkManager] onTaskStopped input was not valid JSON: $e',
          );
        }
      }

      final budget = resolveStopHandlerBudget(args);
      try {
        final handler = PluginUtilities.getCallbackFromHandle(
          CallbackHandle.fromRawHandle(handle),
        );
        if (handler is! DartWorkerStoppedCallback) {
          developer.log(
            '[NativeWorkManager] onStopped handle $handle resolved to '
            '${handler.runtimeType}, expected DartWorkerStoppedCallback '
            '(Future<void> Function(Map<String, dynamic>?)).',
            level: 1000,
          );
          return null;
        }
        // Bind the execution's Zone so a stop handler can itself call
        // isTaskCancelled() and resolve against the right execution (issue #72).
        await runZoned(
          () => handler(input).timeout(budget, onTimeout: () {
            developer.log(
              '[NativeWorkManager] onStopped handler did not finish within '
              '${budget.inMilliseconds} ms — abandoning it.',
              level: 900,
            );
          }),
          zoneValues: {
            executionIdZoneKey: input?['__executionId'] as String?,
          },
        );
      } catch (e, stackTrace) {
        // Swallow: the task is already being torn down, and a thrown channel
        // reply here would only mask the native-side stop log.
        developer.log('[NativeWorkManager] onStopped handler threw: $e');
        developer.log('Stack trace: $stackTrace');
      }
      return null;
    }

    throw MissingPluginException('Unknown method: ${call.method}');
  });
}

class NativeWorkManager {
  NativeWorkManager._();

  static bool _initialized = false;
  static int? _configuredMaxConcurrentTasks;
  static bool _enforceHttps = false;
  static bool _blockPrivateIPs = false;
  static bool _registerPlugins = false;

  /// Whether HTTPS is enforced for all background HTTP tasks.
  @internal
  static bool get enforceHttps => _enforceHttps;

  /// Whether private/loopback IPs are blocked for background HTTP tasks.
  @internal
  static bool get blockPrivateIPs => _blockPrivateIPs;

  /// Whether plugins are registered in the background Flutter Engine.
  @internal
  static bool get registerPluginsEnabled => _registerPlugins;

  /// Internal testing only - resets security flags.
  @visibleForTesting
  static void resetSecurityFlags() {
    _enforceHttps = false;
    _blockPrivateIPs = false;
    _registerPlugins = false;
  }

  /// Internal testing only - resets initialized state so initialize() can be
  /// called again with different parameters in the same test process.
  @visibleForTesting
  static void resetInitializedState() {
    _initialized = false;
    _configuredMaxConcurrentTasks = null;
    _initCompleter = null;
    _enforceHttps = false;
    _blockPrivateIPs = false;
    _registerPlugins = false;
  }

  // Completer used to make concurrent initialize() calls wait on the first one
  // rather than racing past the _initialized flag check.
  static Completer<void>? _initCompleter;
  static final Map<String, DartWorkerCallback> _dartWorkers = {};

  // Observability
  static StreamSubscription<TaskEvent>? _observabilityEventSub;
  static StreamSubscription<TaskProgress>? _observabilityProgressSub;

  /// Map of callback IDs to their serializable handles.
  /// Handles can be passed across isolates, unlike function closures.
  static final Map<String, int> _callbackHandles = {};

  /// Issue #75: stop handlers, keyed the same way [_dartWorkers] is. Separate
  /// registry because a [DartWorkerStoppedCallback] returns no value (and will
  /// grow a stop *reason* argument), so it cannot share the worker registry's
  /// type without freezing a signature we already know has to change.
  static final Map<String, DartWorkerStoppedCallback> _onStoppedHandlers = {};

  /// Raw handles for [_onStoppedHandlers] — the headless isolate resolves stop
  /// handlers by handle, never by id, because it never runs initialize().
  static final Map<String, int> _onStoppedHandles = {};

  // ═══════════════════════════════════════════════════════════════════════════
  // INITIALIZATION
  // ═══════════════════════════════════════════════════════════════════════════

  /// Initialize the work manager.
  ///
  /// **REQUIRED:** Must be called before any other method, typically in `main()`.
  ///
  /// ## Basic Usage (Native Workers Only)
  ///
  /// ```dart
  /// void main() async {
  ///   WidgetsFlutterBinding.ensureInitialized();
  ///   await NativeWorkManager.initialize();
  ///   runApp(MyApp());
  /// }
  /// ```
  ///
  /// ## Advanced Usage (With Dart Workers)
  ///
  /// ```dart
  /// void main() async {
  ///   WidgetsFlutterBinding.ensureInitialized();
  ///   await NativeWorkManager.initialize(
  ///     dartWorkers: {
  ///       'customSync': (input) async {
  ///         // Your custom Dart logic
  ///         final data = await fetchDataFromLocalDb();
  ///         await uploadToServer(data);
  ///         return true; // true = success, false = failure
  ///       },
  ///       'cleanup': (input) async {
  ///         await cleanupOldFiles();
  ///         return true;
  ///       },
  ///     },
  ///     debugMode: true,  // Shows notifications for all task events
  ///   );
  ///   runApp(MyApp());
  /// }
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[dartWorkers]** - Optional map of callback IDs to worker functions.
  /// - Only needed if you want to run Dart code in background (Mode 2)
  /// - Each callback receives optional input data as `Map<String, dynamic>`
  /// - Must return `Future<bool>` (true = success, false = failure)
  /// - Callbacks run in a background isolate with Flutter Engine
  ///
  /// **[debugMode]** - Enable debug notifications (default: false).
  /// - Shows notifications when tasks complete with execution time
  /// - Displays success/failure status
  /// - **Only works in debug builds** - automatically disabled in release
  /// - Useful for development and debugging
  ///
  /// ## Platform Considerations
  ///
  /// **Android:**
  /// - No special setup required
  /// - Debug notifications use NotificationManager
  /// - Automatically creates debug notification channel
  ///
  /// **iOS:**
  /// - Debug mode requests notification permissions on first run
  /// - Uses UNUserNotificationCenter
  /// - BGTaskScheduler setup is automatic (reads Info.plist)
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** call initialize() multiple times - it's idempotent but wasteful
  /// ❌ **Don't** forget to call this before scheduling tasks
  /// ❌ **Don't** register anonymous functions as dartWorkers (won't work in background)
  /// ✅ **Do** call this in main() before runApp()
  /// ✅ **Do** use named top-level or static functions for dartWorkers
  ///
  /// ## See Also
  ///
  /// - [enqueue] - Schedule a background task
  /// - [DartWorker] - Create a Dart callback worker
  /// - [NativeWorker] - Create a native worker (no Flutter Engine)
  static Future<void> initialize({
    Map<String, DartWorkerCallback>? dartWorkers,

    /// Issue #75: handlers notified when a running DartWorker is stopped
    /// mid-flight — cancelled, or reclaimed by the OS. Reference one from a
    /// task with `DartWorker(onStoppedId: ...)`.
    ///
    /// Same rules as [dartWorkers]: top-level or static functions only, never
    /// closures, or the background isolate cannot resolve them.
    Map<String, DartWorkerStoppedCallback>? onStoppedHandlers,
    bool debugMode = false,

    /// Maximum worker invocations executing simultaneously per process on
    /// Android and iOS. Must be positive. Persisted for background cold starts.
    /// Does not cap OS RUNNING states or parallel connections within a worker.
    int maxConcurrentTasks = 4,
    int diskSpaceBufferMB = 20,

    /// Automatically delete completed/failed/cancelled task records older than
    /// this many days during initialize(). Set to 0 to disable auto-cleanup.
    /// Default: 30 days (prevents unbounded SQLite growth on long-running apps).
    int cleanupAfterDays = 30,

    /// When true, all HTTP workers reject plain HTTP URLs and only allow HTTPS.
    /// Useful for apps that require transport security across all background tasks.
    /// Default: false (backward compatible).
    bool enforceHttps = false,

    /// When true, HTTP workers block requests to private/loopback IP ranges
    /// (10.x, 172.16-31.x, 192.168.x, 127.x, ::1) to prevent SSRF attacks.
    /// Has no effect on hostnames — only parsed IP literals are checked.
    /// Default: false (backward compatible).
    bool blockPrivateIPs = false,

    /// When true, the background Flutter Engine will automatically register all
    /// plugins (calls GeneratedPluginRegistrant). This is required if you want
    /// to use other plugins (like flutter_local_notifications) inside your
    /// Dart workers.
    ///
    /// WARNING: Enabling this may increase RAM usage (~10-20MB) and may cause
    /// side-effects if other plugins perform cleanup when the background
    /// engine is destroyed (e.g. disconnecting Bluetooth or stopping audio).
    ///
    /// ALTERNATIVE: If you leave this false, you can still register specific
    /// plugins natively via `NativeWorkmanagerPlugin.setPluginRegistrantCallback`.
    ///
    /// Default: false (Zero-Engine I/O principle).
    bool registerPlugins = false,
  }) async {
    if (maxConcurrentTasks < 1) {
      throw RangeError.range(maxConcurrentTasks, 1, null, 'maxConcurrentTasks');
    }
    // If already initializing (concurrent calls), wait on the in-flight future.
    if (_initCompleter != null || _initialized) {
      // initialize() is idempotent: the first call wins. Say so loudly in debug
      // builds instead of silently ignoring a different limit (issue #84).
      if (kDebugMode &&
          _configuredMaxConcurrentTasks != null &&
          _configuredMaxConcurrentTasks != maxConcurrentTasks) {
        debugPrint('[native_workmanager] initialize() already ran with '
            'maxConcurrentTasks=$_configuredMaxConcurrentTasks; ignoring '
            'maxConcurrentTasks=$maxConcurrentTasks.');
      }
      if (_initCompleter != null) return _initCompleter!.future;
      return;
    }
    _configuredMaxConcurrentTasks = maxConcurrentTasks;

    _initCompleter = Completer<void>();
    try {
      await _initializeInternal(
        dartWorkers: dartWorkers,
        onStoppedHandlers: onStoppedHandlers,
        debugMode: debugMode,
        maxConcurrentTasks: maxConcurrentTasks,
        diskSpaceBufferMB: diskSpaceBufferMB,
        cleanupAfterDays: cleanupAfterDays,
        enforceHttps: enforceHttps,
        blockPrivateIPs: blockPrivateIPs,
        registerPlugins: registerPlugins,
      );
      _initialized = true;
      _initCompleter!.complete();
    } catch (e, st) {
      final completer = _initCompleter;
      _initCompleter = null; // allow retry on failure
      completer?.completeError(e, st);
      rethrow;
    }
  }

  static Future<void> _initializeInternal({
    Map<String, DartWorkerCallback>? dartWorkers,
    Map<String, DartWorkerStoppedCallback>? onStoppedHandlers,
    bool debugMode = false,
    int maxConcurrentTasks = 4,
    int diskSpaceBufferMB = 20,
    int cleanupAfterDays = 30,
    bool enforceHttps = false,
    bool blockPrivateIPs = false,
    bool registerPlugins = false,
  }) async {
    _enforceHttps = enforceHttps;
    _blockPrivateIPs = blockPrivateIPs;
    _registerPlugins = registerPlugins;

    // Phase 2: Register DevTools Extension Service
    registerDevToolsExtensions();

    // Register Dart workers and compute their handles
    if (dartWorkers != null) {
      _dartWorkers.addAll(dartWorkers);

      // Compute callback handles for each worker
      for (final entry in dartWorkers.entries) {
        final callbackId = entry.key;
        final callback = entry.value;

        // Get the handle for this callback
        final handle = PluginUtilities.getCallbackHandle(callback);

        if (handle == null) {
          throw StateError(
            'Failed to get callback handle for "$callbackId". '
            'Ensure the callback is a top-level or static function, '
            'NOT an anonymous function or instance method.\n'
            '\n'
            'Example CORRECT:\n'
            '  Future<bool> myCallback(Map<String, dynamic>? input) async { ... }\n'
            '  dartWorkers: {"myCallback": myCallback}\n'
            '\n'
            'Example WRONG:\n'
            '  dartWorkers: {"bad": (input) async => true} // Anonymous function!',
          );
        }

        _callbackHandles[callbackId] = handle.toRawHandle();
      }
    }

    // Issue #75: same shape as the dartWorkers loop above, deliberately —
    // two registries validating differently is exactly the parity gap
    // channel_method_parity_test.dart exists to catch.
    if (onStoppedHandlers != null) {
      _onStoppedHandlers.addAll(onStoppedHandlers);

      for (final entry in onStoppedHandlers.entries) {
        final onStoppedId = entry.key;
        final handler = entry.value;

        final handle = PluginUtilities.getCallbackHandle(handler);

        if (handle == null) {
          throw StateError(
            'Failed to get callback handle for onStopped handler "$onStoppedId". '
            'Ensure the handler is a top-level or static function, '
            'NOT an anonymous function or instance method.\n'
            '\n'
            'Example CORRECT:\n'
            '  Future<void> onMyWorkerStopped(Map<String, dynamic>? input) async { ... }\n'
            '  onStoppedHandlers: {"onMyWorkerStopped": onMyWorkerStopped}\n'
            '\n'
            'Example WRONG:\n'
            '  onStoppedHandlers: {"bad": (input) async {}} // Anonymous function!',
          );
        }

        _onStoppedHandles[onStoppedId] = handle.toRawHandle();
      }
    }

    // Set up callback executor
    NativeWorkManagerPlatform.instance.setCallbackExecutor(
      _executeDartCallback,
    );

    // Issue #75: main-isolate stop-handler executor (foreground / simulator).
    NativeWorkManagerPlatform.instance.setStoppedExecutor(
      _executeDartStoppedHandler,
    );

    // Set up chain enqueue callback
    TaskChainBuilder.enqueueCallback = _enqueueChain;

    // Get callback handle for the dispatcher if any Dart workers registered
    int? callbackHandle;
    if (dartWorkers != null && dartWorkers.isNotEmpty) {
      // Get handle of the callback dispatcher
      callbackHandle = PluginUtilities.getCallbackHandle(
        _callbackDispatcher,
      )?.toRawHandle();
    }

    // Initialize platform with config.
    await NativeWorkManagerPlatform.instance.initialize(
      callbackHandle: callbackHandle,
      debugMode: debugMode,
      maxConcurrentTasks: maxConcurrentTasks,
      diskSpaceBufferMB: diskSpaceBufferMB,
      cleanupAfterDays: cleanupAfterDays,
      enforceHttps: enforceHttps,
      blockPrivateIPs: blockPrivateIPs,
      registerPlugins: registerPlugins,
    );
    // _initialized is set by the caller (initialize()) after this returns.
  }

  static void _checkInitialized() {
    if (!_initialized) {
      throw StateError(
        'NativeWorkManager not initialized. '
        'Call NativeWorkManager.initialize() first.',
      );
    }
  }

  static Future<bool> _executeDartCallback(
    String callbackId,
    Map<String, dynamic>? input,
  ) async {
    final callback = _dartWorkers[callbackId];
    if (callback == null) {
      throw StateError('No Dart worker registered for: $callbackId');
    }

    return callback(input);
  }

  /// Issue #75: run a stop handler on the main isolate.
  ///
  /// Unlike [_executeDartCallback] an unregistered id is logged rather than
  /// thrown: a task whose handler was never registered is a developer mistake
  /// worth surfacing, but the task is already being torn down and there is
  /// nothing useful for the native side to do with an exception.
  static Future<void> _executeDartStoppedHandler(
    String onStoppedId,
    Map<String, dynamic>? input,
  ) async {
    final handler = _onStoppedHandlers[onStoppedId];
    if (handler == null) {
      developer.log(
        '[NativeWorkManager] No onStopped handler registered for '
        '"$onStoppedId". Register it in NativeWorkManager.initialize('
        'onStoppedHandlers: {"$onStoppedId": ...}).',
        level: 900,
      );
      return;
    }
    await handler(input);
  }

  /// Resolve [onStoppedId] to its raw handle for the native bridge (issue #75).
  ///
  /// Throws if the id was never registered — unlike the teardown-time lookup in
  /// [_executeDartStoppedHandler], this runs at *enqueue* time, where failing
  /// loudly is exactly right: the task has not been scheduled yet and the
  /// developer can still fix the registration.
  static int? _resolveOnStoppedHandle(String? onStoppedId) {
    if (onStoppedId == null) return null;
    final handle = _onStoppedHandles[onStoppedId];
    if (handle == null) {
      throw StateError(
        'onStopped handler "$onStoppedId" not registered.\n'
        'Register it in NativeWorkManager.initialize():\n'
        '  await NativeWorkManager.initialize(\n'
        '    onStoppedHandlers: {\n'
        '      "$onStoppedId": (input) async { ... },\n'
        '    },\n'
        '  );',
      );
    }
    return handle;
  }

  /// Resolves a [Worker] for the platform channel.
  ///
  /// If [worker] is a plain [DartWorker], this validates that its callback is
  /// registered and returns the equivalent [DartWorkerInternal] carrying the
  /// resolved native callback handle — plus, when [constraints] is given and
  /// the platform is iOS, constraints promoted to a heavy task (a DartWorker
  /// spins up a Flutter Engine, so it needs BGProcessingTask's larger budget
  /// instead of BGAppRefreshTask's ~30s, the same promotion [enqueue] always
  /// applied). Any other worker — including an already-resolved
  /// [DartWorkerInternal] — passes through unchanged.
  ///
  /// This is the single choke point for every Dart→native path that can carry
  /// a [DartWorker]: [enqueue], task chains ([_enqueueChain]), [TaskGraph]
  /// nodes (via [enqueueTaskGraph]), and [registerRemoteTrigger]. Before this
  /// existed, only [enqueue] and task chains did the conversion — a
  /// DartWorker placed in a TaskGraph node or a RemoteTriggerRule mapping
  /// reached native with no callbackHandle at all, so its callback could
  /// never be resolved (found by the 2026-09-23 lib/ audit). Task chains also
  /// silently skipped the iOS heavy-task promotion that plain enqueue()
  /// applied, which this fixes as a side effect of sharing one implementation.
  @internal
  static (Worker, Constraints?) resolveWorkerForWire(
    Worker worker, [
    Constraints? constraints,
  ]) {
    if (worker is! DartWorker) return (worker, constraints);

    if (!_dartWorkers.containsKey(worker.callbackId)) {
      throw StateError(
        'Dart worker "${worker.callbackId}" not registered.\n'
        'Register it in NativeWorkManager.initialize():\n'
        '  await NativeWorkManager.initialize(\n'
        '    dartWorkers: {\n'
        '      "${worker.callbackId}": (input) async { ... },\n'
        '    },\n'
        '  );',
      );
    }

    var resolvedConstraints = constraints;
    if (resolvedConstraints != null &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !resolvedConstraints.isHeavyTask) {
      resolvedConstraints = resolvedConstraints.copyWith(isHeavyTask: true);
      developer.log(
        'NativeWorkManager: DartWorker on iOS detected. Promoting to heavy task '
        '(isHeavyTask=true) to prevent OS termination.',
        name: 'NativeWorkManager',
      );
    }

    final callbackHandle = _callbackHandles[worker.callbackId];
    if (callbackHandle == null) {
      throw StateError(
        'INTERNAL ERROR: Callback handle not found for "${worker.callbackId}". '
        'This should never happen. Please report this bug.',
      );
    }

    final resolvedWorker = DartWorkerInternal(
      callbackId: worker.callbackId,
      callbackHandle: callbackHandle,
      input: worker.input,
      autoDispose: worker.autoDispose,
      timeoutMs: worker.timeoutMs,
      onStoppedId: worker.onStoppedId,
      onStoppedHandle: _resolveOnStoppedHandle(worker.onStoppedId),
      cancelGraceMs: worker.cancelGrace?.inMilliseconds,
    );

    return (resolvedWorker, resolvedConstraints);
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // TASK SCHEDULING
  // ═══════════════════════════════════════════════════════════════════════════

  /// Schedule a background task.
  ///
  /// This is the primary method for scheduling work to be executed in the background.
  /// Tasks can be one-time, periodic, or triggered by specific conditions.
  ///
  /// ## Basic Examples
  ///
  /// **Immediate one-time task:**
  /// ```dart
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'quick-sync',
  ///   trigger: TaskTrigger.oneTime(),
  ///   worker: NativeWorker.httpRequest(
  ///     url: 'https://api.example.com/ping',
  ///     method: HttpMethod.post,
  ///   ),
  /// );
  /// ```
  ///
  /// **Delayed task:**
  /// ```dart
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'delayed-upload',
  ///   trigger: TaskTrigger.oneTime(delay: Duration(minutes: 15)),
  ///   worker: NativeWorker.httpUpload(
  ///     url: 'https://api.example.com/upload',
  ///     filePath: '/path/to/file.jpg',
  ///   ),
  /// );
  /// ```
  ///
  /// **Periodic task (every hour):**
  /// ```dart
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'hourly-sync',
  ///   trigger: TaskTrigger.periodic(Duration(hours: 1)),
  ///   worker: NativeWorker.httpSync(url: 'https://api.example.com/sync'),
  ///   constraints: Constraints.networkRequired,
  /// );
  /// ```
  ///
  /// **Task with constraints:**
  /// ```dart
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'battery-safe-task',
  ///   trigger: TaskTrigger.oneTime(),
  ///   worker: NativeWorker.httpDownload(
  ///     url: 'https://example.com/large-file.zip',
  ///     savePath: '/path/to/save.zip',
  ///   ),
  ///   constraints: Constraints(
  ///     requiresCharging: true,
  ///     requiresWifi: true,
  ///   ),
  /// );
  /// ```
  ///
  /// **Tagged tasks for bulk operations:**
  /// ```dart
  /// // Schedule multiple tasks with same tag
  /// for (var i = 0; i < 5; i++) {
  ///   await NativeWorkManager.enqueue(
  ///     taskId: 'upload-$i',
  ///     trigger: TaskTrigger.oneTime(),
  ///     worker: NativeWorker.httpUpload(
  ///       url: 'https://api.example.com/upload',
  ///       filePath: '/path/to/file$i.jpg',
  ///     ),
  ///     tag: 'batch-upload',  // Same tag for all
  ///   );
  /// }
  ///
  /// // Later, cancel all at once
  /// await NativeWorkManager.cancelByTag(tag: 'batch-upload');
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[taskId]** *(required)* - Unique identifier for the task.
  /// - Must not be empty
  /// - Used to cancel, query, or update the task
  /// - If duplicate ID exists, behavior depends on [existingPolicy]
  ///
  /// **[trigger]** *(required)* - When the task should execute.
  /// - `TaskTrigger.oneTime()` - Execute once (optionally with delay)
  /// - `TaskTrigger.periodic(duration)` - Repeat every duration (min 15 minutes)
  /// - See [TaskTrigger] for all options
  ///
  /// **[worker]** *(required)* - What work to perform.
  /// - `NativeWorker.*` - Native workers (no Flutter Engine, fast startup)
  /// - `DartWorker` - Run Dart code (requires Flutter Engine)
  /// - See [NativeWorker] and [DartWorker] for details
  ///
  /// **[constraints]** *(optional)* - Execution conditions (default: no constraints).
  /// - `Constraints.networkRequired` - Requires any network
  /// - `Constraints.heavyTask` - Requires charging + WiFi
  /// - Custom: `Constraints(requiresCharging: true, ...)`
  /// - See [Constraints] for all options
  ///
  /// **[existingPolicy]** *(optional)* - Handle duplicate task IDs (default: replace).
  /// - `ExistingTaskPolicy.replace` - Cancel old, schedule new
  /// - `ExistingTaskPolicy.keep` - Keep old, ignore new
  /// - `ExistingTaskPolicy.update` - Periodic: new input and constraints, same
  ///   schedule. One-time: same as replace
  ///
  /// **[tag]** *(optional)* - Group related tasks for bulk operations.
  /// - Must not be empty string (use null if no tag)
  /// - Use with [cancelByTag] and [getTasksByTag]
  /// - Multiple tasks can share the same tag
  ///
  /// **[deadline]** *(optional, one-time tasks only)* - Latest time the task may
  /// start. A task that has not started by then is skipped instead of run, so a
  /// run the OS delayed for hours cannot act on stale data.
  /// - Already passed at `enqueue()`: nothing is scheduled and the result is
  ///   [ScheduleResult.deadlineAlreadyPassed].
  /// - Passes while the task waits (delay, constraints, a busy
  ///   `maxConcurrentTasks` slot): the task is skipped and emits a failed
  ///   [TaskEvent] with [TaskEvent.isDeadlineExceeded] set. It is not retried.
  /// - A retry that starts after the deadline is skipped the same way.
  /// - Throws [ArgumentError] with any trigger other than
  ///   [TaskTrigger.oneTime]: a periodic task would be skipped forever, and an
  ///   exact alarm is not deferred in the first place.
  ///
  /// ## Platform Considerations
  ///
  /// **Android:**
  /// - Periodic tasks have minimum interval of 15 minutes (OS limitation)
  /// - Constraints enforced by WorkManager
  /// - Exact timing not guaranteed (OS may defer tasks)
  ///
  /// **iOS:**
  /// - Periodic tasks use BGAppRefreshTask (runs opportunistically)
  /// - One-time tasks use BGProcessingTask
  /// - Task may not run immediately even without delay
  /// - Charging/battery constraints are advisory only
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** use periodic intervals < 15 minutes (will throw error)
  /// ❌ **Don't** expect exact timing - OS may defer tasks
  /// ❌ **Don't** use empty string for tag (use null instead)
  /// ❌ **Don't** schedule too many tasks (performance impact)
  /// ✅ **Do** use tags for managing related tasks
  /// ✅ **Do** use constraints to optimize battery life
  /// ✅ **Do** handle task failure gracefully
  ///
  /// ## Error Handling
  ///
  /// This method may throw:
  /// - `ArgumentError` - Invalid parameters (empty taskId, invalid URL, etc.)
  /// - `StateError` - NativeWorkManager not initialized or unregistered DartWorker
  ///
  /// ## Returns
  ///
  /// A [TaskHandler] which allows tracking progress and completion of this specific task,
  /// and contains the [ScheduleResult] from the OS.
  ///
  /// ## See Also
  ///
  /// - [TaskHandler] - Controller for tracking task progress and result
  /// - [cancel] - Cancel a specific task
  /// - [cancelByTag] - Cancel all tasks with a tag
  /// - [cancelAll] - Cancel all scheduled tasks
  /// - [NativeWorkManager.getTaskStatus] - Check task status
  /// - [TaskTrigger] - Available trigger types
  /// - [Constraints] - Available constraints
  static Future<TaskHandler> enqueue({
    required String taskId,
    TaskTrigger trigger = const TaskTrigger.oneTime(),
    required Worker worker,
    Constraints constraints = const Constraints(),
    ExistingTaskPolicy existingPolicy = ExistingTaskPolicy.replace,
    String? tag,
    DateTime? deadline,
  }) async {
    _checkInitialized();

    // Validation
    if (taskId.isEmpty) {
      throw ArgumentError(
        'taskId cannot be empty. '
        'Use a unique identifier like "sync-${DateTime.now().millisecondsSinceEpoch}"',
      );
    }

    // Validate tag if provided
    if (tag != null && tag.isEmpty) {
      throw ArgumentError(
        'tag cannot be empty string. '
        'Either provide a valid tag or omit the parameter.',
      );
    }

    // Validate periodic trigger interval (Android minimum)
    if (trigger is PeriodicTrigger) {
      if (trigger.interval < const Duration(minutes: 15)) {
        throw ArgumentError(
          'Periodic interval must be at least 15 minutes on Android.\n'
          'Current: ${trigger.interval.inMinutes} minutes\n'
          'Minimum: 15 minutes\n'
          'Use TaskTrigger.oneTime() for immediate execution.',
        );
      }
      if (trigger.initialDelay != null && trigger.initialDelay!.isNegative) {
        throw ArgumentError(
          'initialDelay cannot be negative.\n'
          'Current: ${trigger.initialDelay}',
        );
      }
    }

    // ExactTrigger is Android-only. BGTaskScheduler on iOS does not support
    // exact alarm scheduling — tasks fire within an OS-determined window that
    // can be hours late. Throw early so developers get a clear error rather
    // than silent misfires that are hard to debug.
    if (trigger is ExactTrigger &&
        defaultTargetPlatform == TargetPlatform.iOS) {
      throw UnsupportedError(
        'ExactTrigger is not supported on iOS.\n'
        'BGTaskScheduler cannot guarantee exact timing — tasks may run '
        'hours after the scheduled time depending on OS conditions.\n'
        'Alternatives:\n'
        '  • TaskTrigger.windowed() — approximate window (recommended)\n'
        '  • TaskTrigger.oneTime()  — run as soon as possible\n'
        '  • Local notifications (flutter_local_notifications) for user-visible alarms',
      );
    }

    if (deadline != null) {
      if (trigger is! OneTimeTrigger) {
        throw ArgumentError.value(
          deadline,
          'deadline',
          'is only supported with TaskTrigger.oneTime(). A periodic task would '
              'be skipped on every run after it, and an exact alarm is not '
              'deferred by the OS in the first place.',
        );
      }
      if (!deadline.isAfter(DateTime.now())) {
        // Nothing is scheduled: running a task whose deadline has already
        // passed is exactly what the deadline is there to prevent.
        return TaskHandler(
          taskId: taskId,
          scheduleResult: ScheduleResult.deadlineAlreadyPassed,
        );
      }
    }

    // Validate DartWorker registration and prepare worker data
    final (workerToEnqueue, resolvedConstraints) =
        resolveWorkerForWire(worker, constraints);
    final finalConstraints = resolvedConstraints ?? constraints;

    final scheduleResult = await NativeWorkManagerPlatform.instance.enqueue(
      taskId: taskId,
      trigger: trigger,
      worker: workerToEnqueue,
      constraints: finalConstraints,
      existingPolicy: existingPolicy,
      tag: tag,
      deadline: deadline,
    );

    return TaskHandler(
      taskId: taskId,
      scheduleResult: scheduleResult,
    );
  }

  /// Cancel all tasks with a specific tag.
  ///
  /// This is the recommended way to cancel groups of related tasks. Much more
  /// efficient than canceling tasks individually.
  ///
  /// ## Example - Batch Upload Cancellation
  ///
  /// ```dart
  /// // Schedule multiple upload tasks with same tag
  /// for (var i = 0; i < 10; i++) {
  ///   await NativeWorkManager.enqueue(
  ///     taskId: 'upload-$i',
  ///     trigger: TaskTrigger.oneTime(),
  ///     worker: NativeWorker.httpUpload(
  ///       url: 'https://api.example.com/upload',
  ///       filePath: files[i],
  ///     ),
  ///     tag: 'batch-upload',
  ///   );
  /// }
  ///
  /// // User cancels upload - cancel all 10 tasks at once
  /// await NativeWorkManager.cancelByTag(tag: 'batch-upload');
  /// ```
  ///
  /// ## Example - Feature-Based Cancellation
  ///
  /// ```dart
  /// // Tag tasks by feature
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'photo-sync',
  ///   trigger: TaskTrigger.periodic(Duration(hours: 6)),
  ///   worker: ...,
  ///   tag: 'photo-feature',
  /// );
  ///
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'photo-cleanup',
  ///   trigger: TaskTrigger.periodic(Duration(days: 1)),
  ///   worker: ...,
  ///   tag: 'photo-feature',
  /// );
  ///
  /// // User disables photo feature - cancel all related tasks
  /// await NativeWorkManager.cancelByTag(tag: 'photo-feature');
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[tag]** *(required)* - The tag to match.
  /// - Must not be empty
  /// - Case-sensitive exact match
  /// - Only tasks with exactly this tag will be canceled
  ///
  /// ## Behavior
  ///
  /// - Cancels ALL tasks that have the specified tag
  /// - Does nothing if no tasks have the tag (no error thrown)
  /// - Tasks are canceled immediately (won't execute even if scheduled)
  /// - Running tasks may complete before cancellation takes effect
  ///
  /// ## Platform Notes
  ///
  /// **Android:** Uses WorkManager.cancelAllWorkByTag()
  /// **iOS:** Cancels all BGTaskRequest instances with matching identifier prefix
  ///
  /// ## See Also
  ///
  /// - [cancel] - Cancel a specific task by ID
  /// - [cancelAll] - Cancel all scheduled tasks
  /// - [getTasksByTag] - Query tasks by tag
  static Future<void> cancelByTag({required String tag}) async {
    _checkInitialized();

    if (tag.isEmpty) {
      throw ArgumentError('tag cannot be empty');
    }

    return NativeWorkManagerPlatform.instance.cancelByTag(tag: tag);
  }

  /// Cancel every task whose worker class is [workerClassName], whatever its
  /// tag or task ID.
  ///
  /// The name is [Worker.workerClassName] of the worker the task was enqueued
  /// with: for example `'HttpDownloadWorker'`, the class name given to
  /// [NativeWorker.custom], or `'DartCallbackWorker'` for every [DartWorker].
  ///
  /// ```dart
  /// // The user signed out: stop every pending upload, whoever scheduled it.
  /// await NativeWorkManager.cancelByWorkerClass('HttpUploadWorker');
  /// ```
  ///
  /// Like [cancelByTag], it covers standalone tasks the plugin knows about
  /// from its task store; a task already running is asked to stop, and may
  /// finish first. Does nothing when no task matches.
  ///
  /// Added in 1.12.0.
  static Future<void> cancelByWorkerClass(String workerClassName) async {
    _checkInitialized();

    if (workerClassName.trim().isEmpty) {
      throw ArgumentError('workerClassName cannot be empty');
    }

    return NativeWorkManagerPlatform.instance
        .cancelByWorkerClass(workerClassName: workerClassName);
  }

  /// Get all tasks with a specific tag.
  ///
  /// Returns a list of task IDs that have the given tag.
  ///
  /// ```dart
  /// List<String> syncTasks = await NativeWorkManager.getTasksByTag(tag: 'sync-group');
  /// print('Found ${syncTasks.length} sync tasks');
  /// ```
  static Future<List<String>> getTasksByTag({required String tag}) async {
    _checkInitialized();

    if (tag.isEmpty) {
      throw ArgumentError('tag cannot be empty');
    }

    return NativeWorkManagerPlatform.instance.getTasksByTag(tag: tag);
  }

  /// Get all tags currently in use.
  ///
  /// Returns a list of all unique tags that have been assigned to tasks.
  ///
  /// ```dart
  /// List<String> allTags = await NativeWorkManager.getAllTags();
  /// print('Active tag groups: $allTags');
  /// ```
  static Future<List<String>> getAllTags() async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.getAllTags();
  }

  /// Cancel a specific task by its ID.
  ///
  /// Use this to cancel individual tasks. For canceling multiple related tasks,
  /// consider using [cancelByTag] instead.
  ///
  /// ## Example
  ///
  /// ```dart
  /// // Schedule a task
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'daily-sync',
  ///   trigger: TaskTrigger.periodic(Duration(days: 1)),
  ///   worker: NativeWorker.httpSync(url: 'https://api.example.com/sync'),
  /// );
  ///
  /// // Later, cancel it
  /// await NativeWorkManager.cancel(taskId: 'daily-sync');
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[taskId]** *(required)* - The ID of the task to cancel.
  ///
  /// ## Behavior
  ///
  /// - Cancels the task with the specified ID
  /// - Does nothing if task doesn't exist (no error thrown)
  /// - Task won't execute after cancellation
  /// - If task is currently running, may complete before cancellation takes effect
  ///
  /// ## See Also
  ///
  /// - [cancelByTag] - Cancel multiple tasks by tag
  /// - [cancelAll] - Cancel all tasks
  static Future<void> cancel({required String taskId}) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.cancel(taskId: taskId);
  }

  /// Cancel all scheduled tasks.
  ///
  /// **Use with caution!** This cancels every task managed by NativeWorkManager,
  /// including periodic tasks, delayed tasks, and tasks from other parts of your app.
  ///
  /// ## Example - App Logout
  ///
  /// ```dart
  /// // User logs out - cancel all background sync tasks
  /// await NativeWorkManager.cancelAll();
  /// ```
  ///
  /// ## Example - Reset App State
  ///
  /// ```dart
  /// Future<void> resetApp() async {
  ///   // Clear all background tasks
  ///   await NativeWorkManager.cancelAll();
  ///
  ///   // Clear local data
  ///   await clearLocalDatabase();
  ///
  ///   // Restart app
  ///   await restartApp();
  /// }
  /// ```
  ///
  /// ## Behavior
  ///
  /// - Cancels ALL tasks regardless of ID, tag, or status
  /// - Does not throw error if no tasks exist
  /// - Running tasks may complete before cancellation takes effect
  /// - This is a destructive operation - tasks cannot be recovered
  ///
  /// ## Alternatives
  ///
  /// Consider these alternatives for more granular control:
  /// - Use [cancelByTag] to cancel groups of related tasks
  /// - Use [cancel] to cancel specific tasks
  ///
  /// ## Platform Notes
  ///
  /// **Android:** Calls WorkManager.cancelAllWork()
  /// **iOS:** Cancels all pending BGTaskRequest instances
  ///
  /// ## See Also
  ///
  /// - [cancel] - Cancel specific task
  /// - [cancelByTag] - Cancel tasks by tag
  static Future<void> cancelAll() async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.cancelAll();
  }

  /// Report progress from inside a [DartWorker] callback.
  ///
  /// Call this from your [DartWorkerCallback] to emit progress events that
  /// will appear in [NativeWorkManager.progress] on the UI side.
  ///
  /// The [taskId] is injected into the callback input map under the key
  /// `'__taskId'`. Read it and forward to this method:
  ///
  /// ```dart
  /// await NativeWorkManager.initialize(
  ///   dartWorkers: {
  ///     'processFiles': (input) async {
  ///       final taskId = input?['__taskId'] as String?;
  ///       for (var i = 1; i <= 10; i++) {
  ///         await processFile(i);
  ///         await NativeWorkManager.reportDartWorkerProgress(
  ///           taskId: taskId,
  ///           progress: (i / 10 * 100).round(),
  ///           message: 'Processing file $i / 10',
  ///         );
  ///       }
  ///       return true;
  ///     },
  ///   },
  /// );
  /// ```
  ///
  /// **Thread safety:** Safe to call from any isolate that has access to the
  /// `dev.brewkits/dart_worker_channel` MethodChannel (i.e., the background
  /// isolate spawned by DartWorker execution).
  ///
  /// Does nothing if [taskId] is null or empty (avoids need for null checks in
  /// callers that cannot guarantee a taskId is present).
  static Future<void> reportDartWorkerProgress({
    String? taskId,
    required int progress,
    String? message,
  }) async {
    if (taskId == null || taskId.isEmpty) return;
    const channel = MethodChannel('dev.brewkits/dart_worker_channel');
    await channel.invokeMethod<void>('reportProgress', <String, Object?>{
      'taskId': taskId,
      'progress': progress.clamp(0, 100),
      if (message != null) 'message': message,
    });
  }

  /// Check whether [taskId] has been cancelled or stopped by the OS.
  ///
  /// Issue #66: cancelling a task (via [cancel]/[cancelAll], or the OS
  /// reclaiming background time) does **not** interrupt a running
  /// `DartWorker` callback — Dart has no API to preemptively abort a
  /// `Future` that is already executing. A callback doing long-running work
  /// must instead poll this **cooperatively** and return promptly once it
  /// turns `true`:
  ///
  /// ```dart
  /// 'longSync': (input) async {
  ///   final taskId = input?['__taskId'] as String?;
  ///   for (var i = 1; i <= 100; i++) {
  ///     if (taskId != null && await NativeWorkManager.isTaskCancelled(taskId)) {
  ///       return false; // bail out — do not keep working
  ///     }
  ///     await processChunk(i);
  ///   }
  ///   return true;
  /// },
  /// ```
  ///
  /// An `await longRunningOperation()` with no cancellation checks of its own
  /// will keep running regardless of this API — break such work into chunks
  /// (or pass cancellation into the operation itself) so there is a point to
  /// check from.
  ///
  /// **Thread safety:** Safe to call from any isolate that has access to the
  /// `dev.brewkits/dart_worker_channel` MethodChannel (i.e., the background
  /// isolate spawned by DartWorker execution, or the main isolate when the
  /// callback runs in the foreground).
  ///
  /// Returns `false` (never throws) if [taskId] is empty or the platform
  /// channel call fails — a transient failure to check must not be mistaken
  /// for "not cancelled forever," but it also must not crash the caller.
  static Future<bool> isTaskCancelled(String taskId) async {
    if (taskId.isEmpty) return false;
    const channel = MethodChannel('dev.brewkits/dart_worker_channel');
    try {
      // Issue #72: pass along the current execution's own id (bound by
      // `_callbackDispatcher` around this callback invocation), if any, so
      // native can answer precisely for THIS execution instead of by bare
      // taskId — which two concurrent executions of the same taskId
      // (e.g. ExistingWorkPolicy.REPLACE) would otherwise answer for each
      // other. Falls back to the coarse by-taskId check when called from
      // outside that Zone (e.g. main-isolate code with no dispatched
      // execution in scope).
      final executionId = Zone.current[executionIdZoneKey] as String?;
      final result =
          await channel.invokeMethod<bool>('isTaskCancelled', <String, Object?>{
        'taskId': taskId,
        if (executionId != null) 'executionId': executionId,
      });
      return result ?? false;
    } catch (e) {
      developer.log('[NativeWorkManager] isTaskCancelled($taskId) failed: $e');
      return false;
    }
  }

  /// Get the current status of a task.
  ///
  /// Query the execution state of a specific task. Useful for showing
  /// task progress in your UI or debugging task execution.
  ///
  /// ## Example - Show Upload Status
  ///
  /// ```dart
  /// final status = await NativeWorkManager.getTaskStatus(taskId: 'photo-upload');
  ///
  /// switch (status) {
  ///   case TaskStatus.enqueued:
  ///     print('Upload is waiting to start');
  ///     break;
  ///   case TaskStatus.running:
  ///     print('Upload in progress...');
  ///     break;
  ///   case TaskStatus.succeeded:
  ///     print('Upload complete!');
  ///     break;
  ///   case TaskStatus.failed:
  ///     print('Upload failed');
  ///     break;
  ///   case TaskStatus.cancelled:
  ///     print('Upload was canceled');
  ///     break;
  ///   case null:
  ///     print('Task not found');
  ///     break;
  /// }
  /// ```
  ///
  /// ## Example - UI Integration
  ///
  /// ```dart
  /// class UploadStatusWidget extends StatefulWidget {
  ///   @override
  ///   State createState() => _UploadStatusWidgetState();
  /// }
  ///
  /// class _UploadStatusWidgetState extends State<UploadStatusWidget> {
  ///   TaskStatus? _status;
  ///
  ///   @override
  ///   void initState() {
  ///     super.initState();
  ///     _checkStatus();
  ///     Timer.periodic(Duration(seconds: 1), (_) => _checkStatus());
  ///   }
  ///
  ///   Future<void> _checkStatus() async {
  ///     final status = await NativeWorkManager.getTaskStatus(taskId: 'upload');
  ///     setState(() => _status = status);
  ///   }
  ///
  ///   @override
  ///   Widget build(BuildContext context) {
  ///     if (_status == TaskStatus.running) {
  ///       return CircularProgressIndicator();
  ///     }
  ///     return Text('Status: ${_status ?? 'Not found'}');
  ///   }
  /// }
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[taskId]** *(required)* - The ID of the task to query.
  ///
  /// ## Returns
  ///
  /// A [TaskStatus] enum value, or `null` if the task doesn't exist:
  /// - `TaskStatus.enqueued` - Task is scheduled but not yet started
  /// - `TaskStatus.running` - Task is currently executing
  /// - `TaskStatus.succeeded` - Task completed successfully
  /// - `TaskStatus.failed` - Task failed with an error
  /// - `TaskStatus.cancelled` - Task was canceled
  /// - `null` - Task not found (may have been canceled or completed long ago)
  ///
  /// ## Platform Considerations
  ///
  /// **Android:**
  /// - Status reflects WorkManager's WorkInfo state
  /// - Completed tasks remain queryable for some time
  ///
  /// **iOS:**
  /// - Status may not be available for completed/failed tasks
  /// - Returns null if task is not in pending queue
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** poll this method too frequently (impacts performance)
  /// ❌ **Don't** rely on this for completed tasks (may return null)
  /// ✅ **Do** use [events] stream for real-time task completion notifications
  /// ✅ **Do** cache status locally if polling frequently
  ///
  /// ## See Also
  ///
  /// - [events] - Stream of task completion events
  /// - [progress] - Stream of task progress updates
  /// Get task status.
  static Future<TaskStatus?> getTaskStatus({required String taskId}) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.getTaskStatus(taskId: taskId);
  }

  /// Get detailed task record.
  static Future<TaskRecord?> getTaskRecord({required String taskId}) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.getTaskRecord(taskId: taskId);
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // PAUSE / RESUME
  // ═══════════════════════════════════════════════════════════════════════════

  /// Pause a running download task.
  ///
  /// On **Android**, pausing cancels the WorkManager job but preserves the
  /// partial `.tmp` file so that a subsequent [resume] call can re-enqueue
  /// the worker and OkHttp will send a `Range:` header to resume from the
  /// last downloaded byte. The task is stored in the SQLite task store with
  /// status `"paused"`.
  ///
  /// On **iOS**, the underlying `URLSessionDownloadTask` is cancelled with
  /// resume data. If resume data is available, [resume] will call
  /// `resumeDownload(with:)` to continue from where it left off. If not
  /// (e.g. the download had not yet started), [resume] re-starts from scratch
  /// using the config saved in the task store.
  ///
  /// **Note:** Only `HttpDownloadWorker` tasks support pause/resume. For other
  /// worker types the call is a no-op on the native side.
  static Future<void> pause({required String taskId}) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.pauseTask(taskId: taskId);
  }

  /// Resume a previously paused download task.
  ///
  /// The task must have been paused via [pause] before calling this method.
  /// See [pause] for platform-specific behaviour.
  static Future<void> resume({required String taskId}) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.resumeTask(taskId: taskId);
  }

  /// Pause all running tasks that share a given tag.
  ///
  /// Looks up every task with [tag] via [getTasksByTag] then calls [pause]
  /// on each one concurrently.  Completed, failed, or already-paused tasks
  /// are silently skipped on the native side.
  ///
  /// ```dart
  /// // Pause all active downloads in the "media" group
  /// await NativeWorkManager.pauseByTag('media');
  /// ```
  static Future<void> pauseByTag({required String tag}) async {
    _checkInitialized();
    final taskIds =
        await NativeWorkManagerPlatform.instance.getTasksByTag(tag: tag);
    await Future.wait(
      taskIds.map(
          (id) => NativeWorkManagerPlatform.instance.pauseTask(taskId: id)),
    );
  }

  /// Resume all paused tasks that share a given tag.
  ///
  /// Looks up every task with [tag] via [getTasksByTag] then calls [resume]
  /// on each one concurrently.  Only tasks in the `paused` state will
  /// actually restart; other tasks are silently skipped on the native side.
  ///
  /// ```dart
  /// // Resume all downloads in the "media" group
  /// await NativeWorkManager.resumeByTag('media');
  /// ```
  static Future<void> resumeByTag({required String tag}) async {
    _checkInitialized();
    final taskIds =
        await NativeWorkManagerPlatform.instance.getTasksByTag(tag: tag);
    await Future.wait(
      taskIds.map(
          (id) => NativeWorkManagerPlatform.instance.resumeTask(taskId: id)),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // TASK STORE
  // ═══════════════════════════════════════════════════════════════════════════

  /// Return all tasks from the persistent SQLite task store, newest first.
  ///
  /// Each [TaskRecord] contains the task ID, tag, current status, worker class
  /// name, and timestamps. The store is updated automatically when tasks are
  /// enqueued, completed, failed, cancelled, or paused.
  ///
  /// ```dart
  /// final tasks = await NativeWorkManager.allTasks();
  /// for (final t in tasks) {
  ///   print('${t.taskId}: ${t.status}');
  /// }
  /// ```
  static Future<List<TaskRecord>> allTasks() async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.allTasks();
  }

  /// Fetch the server-suggested filename for a URL by sending a HEAD request
  /// and parsing the `Content-Disposition` header (RFC 6266).
  ///
  /// Returns the sanitized filename string, or `null` if the server did not
  /// provide a `Content-Disposition: attachment; filename=…` header.
  ///
  /// Prefer `filename*=UTF-8''…` (RFC 5987 percent-encoded) when present.
  ///
  /// ```dart
  /// final name = await NativeWorkManager.getServerFilename(
  ///   'https://files.example.com/report.pdf',
  /// );
  /// // name == 'Q4_Report_2024.pdf'
  ///
  /// await NativeWorkManager.enqueue(
  ///   taskId: 'dl-report',
  ///   trigger: const TaskTrigger.oneTime(),
  ///   worker: NativeWorker.httpDownload(
  ///     url: 'https://files.example.com/report.pdf',
  ///     savePath: '/path/to/downloads/$name',
  ///   ),
  /// );
  /// ```
  static Future<String?> getServerFilename(
    String url, {
    Map<String, String>? headers,
    int timeoutMs = 30000,
  }) {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.getServerFilename(
      url: url,
      headers: headers,
      timeoutMs: timeoutMs,
    );
  }

  /// Get the current progress of all running tasks.
  ///
  /// Useful for restoring UI state when the app restarts, allowing you to
  /// "re-attach" to tasks that are still executing in the background.
  ///
  /// Returns a map of task IDs to their most recent [TaskProgress] update.
  static Future<Map<String, TaskProgress>> getRunningProgress() async {
    _checkInitialized();
    final raw = await NativeWorkManagerPlatform.instance.getRunningProgress();
    return raw.map((k, v) =>
        MapEntry(k, TaskProgress.fromMap(Map<String, dynamic>.from(v))));
  }

  /// Open a file with the system default application.
  ///
  /// Launches the OS file viewer for the given [path]. Useful after a download
  /// completes to let the user immediately view/open the downloaded file.
  ///
  /// On **Android**, opens via `Intent.ACTION_VIEW` with a `FileProvider` URI.
  /// Requires the `native_workmanager.provider` FileProvider to be declared in
  /// the app's `AndroidManifest.xml` (added automatically by the plugin).
  ///
  /// On **iOS**, presents a `UIDocumentInteractionController`.
  ///
  /// ```dart
  /// // After download completes:
  /// NativeWorkManager.events.listen((event) async {
  ///   if (event.taskId == 'my-download' && event.success) {
  ///     await NativeWorkManager.openFile('/path/to/downloaded.pdf');
  ///   }
  /// });
  /// ```
  static Future<void> openFile(String path, {String? mimeType}) {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance
        .openFile(path, mimeType: mimeType);
  }

  /// Reports what the OS knows about background battery restrictions.
  ///
  /// Use this to explain to a user why a periodic task is running late. It is a
  /// pure diagnostic — it schedules nothing and does not require [initialize],
  /// so it is safe to call during startup before deciding whether to show a
  /// prompt.
  ///
  /// ```dart
  /// final report = await NativeWorkManager.batteryRestriction();
  /// if (report.isExempt == false) {
  ///   // Periodic work on this device may be deferred well past its interval.
  ///   await NativeWorkManager.openBatteryOptimizationSettings();
  /// }
  /// ```
  ///
  /// Read [BatteryRestrictionReport.isExempt] carefully: it reflects one
  /// stock-Android list, and an OEM power manager can still defer or kill work
  /// on a device that reports `true`. It is not a guarantee that background
  /// work will run on time, and this library does not claim to make it one.
  ///
  /// On iOS every field reports "not applicable" — BGTaskScheduler has its own
  /// budget and there is no exemption to request.
  static Future<BatteryRestrictionReport> batteryRestriction() {
    return NativeWorkManagerPlatform.instance.batteryRestriction();
  }

  /// Why the app's process ended recently, newest first (Android 11+).
  ///
  /// Use it when a background task never reported back: the OS may have killed
  /// the process it ran in. A `DartWorker` runs a Flutter engine in that
  /// process, so it is the usual victim when memory runs short, and Android 17
  /// adds a memory limiter that kills an app over its RAM budget
  /// ([ProcessExitInfo.isMemoryLimiter]).
  ///
  /// ```dart
  /// final exits = await NativeWorkManager.recentProcessExits(max: 5);
  /// if (exits.any((e) => e.isMemoryKill)) {
  ///   // Prefer native workers over DartWorker for this job, or split it up.
  /// }
  /// ```
  ///
  /// Returns at most [max] entries (1 to 50). Empty on iOS, on Android 10 and
  /// older, and when the history cannot be read. Does not require [initialize].
  ///
  /// Added in 1.12.0.
  static Future<List<ProcessExitInfo>> recentProcessExits({int max = 10}) {
    return NativeWorkManagerPlatform.instance
        .recentProcessExits(max: max.clamp(1, 50));
  }

  /// Opens the system battery-optimization settings screen (Android).
  ///
  /// This is the route that needs **no special permission**: it opens the OS
  /// list of apps and lets the user pick yours. Returns `false` if the device
  /// has no such screen, or on iOS.
  ///
  /// Prefer this over [requestDisableBatteryOptimization] unless you have a use
  /// case that can be justified to Google Play — see that method's docs.
  static Future<bool> openBatteryOptimizationSettings() {
    return NativeWorkManagerPlatform.instance.openBatteryOptimizationSettings();
  }

  /// Shows the OS dialog asking the user to exempt this app from battery
  /// optimization (Android).
  ///
  /// **This requires the host app to declare
  /// `android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` in its own
  /// `AndroidManifest.xml`.** This plugin will never declare it: a library
  /// manifest merges into every consumer app, and it is a Play-policy
  /// restricted permission, so declaring it here would drag apps that never
  /// call this API into a policy review. If the permission is absent, this
  /// returns [BatteryOptimizationRequestResult.missingPermission] rather than
  /// throwing.
  ///
  /// Google Play restricts this permission to a short list of app categories.
  /// If your app does not clearly fall into one of them, use
  /// [openBatteryOptimizationSettings] instead — it achieves the same outcome
  /// with one more user tap and no policy exposure.
  ///
  /// The user's answer is not reported synchronously; re-read
  /// [batteryRestriction] after your app resumes to see the result.
  static Future<BatteryOptimizationRequestResult>
      requestDisableBatteryOptimization() {
    return NativeWorkManagerPlatform.instance
        .requestDisableBatteryOptimization();
  }

  /// Set the maximum number of concurrent downloads per host.
  ///
  /// Limits how many simultaneous downloads can target the same server.
  /// Default is 2. Call after [initialize].
  ///
  /// ```dart
  /// await NativeWorkManager.setMaxConcurrentPerHost(3);
  /// ```
  static Future<void> setMaxConcurrentPerHost(int max) {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.setMaxConcurrentPerHost(max);
  }

  /// Return all tasks that match a given [status].
  ///
  /// Queries the persistent task store and filters by status.  Useful for
  /// building download managers, queue dashboards, or retry logic.
  ///
  /// ```dart
  /// final running = await NativeWorkManager.getTasksByStatus(TaskStatus.running);
  /// final paused  = await NativeWorkManager.getTasksByStatus(TaskStatus.paused);
  /// ```
  static Future<List<TaskRecord>> getTasksByStatus(TaskStatus status) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.getTasksByStatus(status: status);
  }

  /// Pause all currently-running tasks.
  ///
  /// Queries the task store for every task in the `running` state, then
  /// calls [pause] on each one concurrently.  Tasks that cannot be paused
  /// (e.g. non-download workers) are silently skipped on the native side.
  ///
  /// ```dart
  /// // Pause everything — e.g. when the user taps "Pause All"
  /// await NativeWorkManager.pauseAll();
  /// ```
  static Future<void> pauseAll() async {
    _checkInitialized();
    final running = await getTasksByStatus(TaskStatus.running);
    await Future.wait(
      running.map((t) =>
          NativeWorkManagerPlatform.instance.pauseTask(taskId: t.taskId)),
    );
  }

  /// Resume all currently-paused tasks.
  ///
  /// Queries the task store for every task in the `paused` state, then
  /// calls [resume] on each one concurrently.
  ///
  /// ```dart
  /// // Resume everything — e.g. when network becomes available again
  /// await NativeWorkManager.resumeAll();
  /// ```
  static Future<void> resumeAll() async {
    _checkInitialized();
    final paused = await getTasksByStatus(TaskStatus.paused);
    await Future.wait(
      paused.map((t) =>
          NativeWorkManagerPlatform.instance.resumeTask(taskId: t.taskId)),
    );
  }

  /// Enqueue multiple tasks at once and return their [ScheduleResult]s.
  ///
  /// Each entry in [requests] maps to one [enqueue] call.  All tasks are
  /// submitted concurrently; the returned list preserves the input order.
  ///
  /// ```dart
  /// final results = await NativeWorkManager.enqueueAll([
  ///   EnqueueRequest(
  ///     taskId: 'dl-1',
  ///     trigger: TaskTrigger.oneTime(),
  ///     worker: NativeWorker.httpDownload(url: urls[0], savePath: paths[0]),
  ///     tag: 'batch-download',
  ///   ),
  ///   EnqueueRequest(
  ///     taskId: 'dl-2',
  ///     trigger: TaskTrigger.oneTime(),
  ///     worker: NativeWorker.httpDownload(url: urls[1], savePath: paths[1]),
  ///     tag: 'batch-download',
  ///   ),
  /// ]);
  ///   final accepted = results.where((r) => r.scheduleResult == ScheduleResult.accepted).length;
  ///   print('$accepted / ${results.length} tasks accepted');
  /// ```
  static Future<List<TaskHandler>> enqueueAll(
    List<EnqueueRequest> requests,
  ) async {
    _checkInitialized();
    return Future.wait(
      requests.map(
        (r) => enqueue(
          taskId: r.taskId,
          trigger: r.trigger,
          worker: r.worker,
          constraints: r.constraints,
          existingPolicy: r.existingPolicy,
          tag: r.tag,
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // TASK CHAINS
  // ═══════════════════════════════════════════════════════════════════════════

  /// Start building a task chain with a single initial task.
  ///
  /// Task chains allow you to define complex multi-step workflows where tasks
  /// execute in sequence or parallel. This is the foundation for building
  /// sophisticated background processing pipelines.
  ///
  /// ## Basic Sequential Chain (A → B → C)
  ///
  /// ```dart
  /// final dir = await getApplicationDocumentsDirectory(); // package:path_provider
  /// await NativeWorkManager.beginWith(
  ///   TaskRequest(
  ///     id: 'download',
  ///     worker: NativeWorker.httpDownload(
  ///       url: 'https://example.com/video.mp4',
  ///       savePath: '${dir.path}/video.mp4',
  ///     ),
  ///   ),
  /// )
  /// .then(TaskRequest(
  ///   id: 'process',
  ///   worker: DartWorker(
  ///     callbackId: 'processVideo',
  ///     input: {'path': '${dir.path}/video.mp4'},
  ///   ),
  /// ))
  /// .then(TaskRequest(
  ///   id: 'upload',
  ///   worker: NativeWorker.httpUpload(
  ///     url: 'https://api.example.com/videos',
  ///     filePath: '${dir.path}/processed_video.mp4',
  ///   ),
  /// ))
  /// .enqueue();
  /// ```
  ///
  /// ## Parallel Tasks (A → \[B1, B2, B3\])
  ///
  /// ```dart
  /// await NativeWorkManager.beginWith(
  ///   TaskRequest(
  ///     id: 'prepare-data',
  ///     worker: DartWorker(callbackId: 'prepareData'),
  ///   ),
  /// )
  /// .then([
  ///   // These 3 tasks run in parallel
  ///   TaskRequest(
  ///     id: 'upload-server1',
  ///     worker: NativeWorker.httpUpload(
  ///       url: 'https://server1.example.com/upload',
  ///       filePath: '/data/file.zip',
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'upload-server2',
  ///     worker: NativeWorker.httpUpload(
  ///       url: 'https://server2.example.com/upload',
  ///       filePath: '/data/file.zip',
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'upload-backup',
  ///     worker: NativeWorker.httpUpload(
  ///       url: 'https://backup.example.com/upload',
  ///       filePath: '/data/file.zip',
  ///     ),
  ///   ),
  /// ])
  /// .enqueue();
  /// ```
  ///
  /// ## Complex Workflow with Constraints
  ///
  /// ```dart
  /// await NativeWorkManager.beginWith(
  ///   TaskRequest(
  ///     id: 'fetch-metadata',
  ///     worker: NativeWorker.httpRequest(
  ///       url: 'https://api.example.com/metadata',
  ///       method: HttpMethod.get,
  ///     ),
  ///   ),
  /// )
  /// .then(TaskRequest(
  ///   id: 'download-file',
  ///   worker: NativeWorker.httpDownload(
  ///     url: 'https://cdn.example.com/large-file.zip',
  ///     savePath: '/downloads/file.zip',
  ///   ),
  /// ))
  /// .then(TaskRequest(
  ///   id: 'extract-and-process',
  ///   worker: DartWorker(callbackId: 'extractZip'),
  /// ))
  /// .named('data-sync-pipeline')
  /// .withConstraints(Constraints.heavyTask)  // Requires charging + WiFi
  /// .enqueue();
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[task]** *(required)* - The first task in the chain.
  /// - Must be a [TaskRequest]
  /// - This task executes before all other tasks in the chain
  ///
  /// ## Returns
  ///
  /// A [TaskChainBuilder] that you can use to:
  /// - Add more tasks with `.then()`
  /// - Set constraints with `.withConstraints()`
  /// - Name the chain with `.named()`
  /// - Execute the chain with `.enqueue()`
  ///
  /// ## Chain Execution Rules
  ///
  /// - **Sequential tasks:** Execute one after another (A → B → C)
  /// - **Parallel tasks:** All start together (`[A, B, C]` → D)
  /// - **Failure handling:** If any task fails, the entire chain stops
  /// - **Constraints:** Applied to the entire chain, not individual tasks
  ///
  /// ## Common Use Cases
  ///
  /// 1. **Download → Process → Upload:** Fetch data, transform it, upload result
  /// 2. **Fetch → Parallel Uploads:** Get data once, upload to multiple servers
  /// 3. **Multi-step Data Sync:** Fetch metadata, download files, process locally
  /// 4. **Backup Pipeline:** Compress files, encrypt, upload to multiple cloud storage
  ///
  /// ## Platform Considerations
  ///
  /// **Android:**
  /// - Uses WorkManager's chain API
  /// - Each task in chain is a separate Work item
  /// - Failure of one task cancels remaining tasks
  ///
  /// **iOS:**
  /// - Simulated via sequential BGTaskRequest scheduling
  /// - Chain state tracked internally
  /// - More reliable on iOS 15+
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** make chains too long (increases failure risk)
  /// ❌ **Don't** use chains for independent tasks (just schedule separately)
  /// ❌ **Don't** rely on exact timing - chains may be delayed by OS
  /// ✅ **Do** handle failures gracefully
  /// ✅ **Do** keep chains focused on related tasks
  /// ✅ **Do** use constraints to ensure suitable execution conditions
  ///
  /// ## See Also
  ///
  /// - [beginWithAll] - Start chain with multiple parallel initial tasks
  /// - [TaskRequest] - Configuration for individual tasks in chain
  /// - [TaskChainBuilder] - Builder for constructing task chains
  static TaskChainBuilder beginWith(TaskRequest task) {
    _checkInitialized();
    return TaskChainBuilder.internal([task]);
  }

  /// Start building a task chain with multiple parallel initial tasks.
  ///
  /// Use this when you want multiple tasks to start simultaneously at the
  /// beginning of a chain, then continue with sequential or parallel steps.
  ///
  /// ## Example - Parallel Download then Process
  ///
  /// ```dart
  /// final dir = await getApplicationDocumentsDirectory(); // package:path_provider
  /// await NativeWorkManager.beginWithAll([
  ///   // These 3 downloads run in parallel
  ///   TaskRequest(
  ///     id: 'download-file1',
  ///     worker: NativeWorker.httpDownload(
  ///       url: 'https://cdn.example.com/file1.zip',
  ///       savePath: '${dir.path}/file1.zip',
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'download-file2',
  ///     worker: NativeWorker.httpDownload(
  ///       url: 'https://cdn.example.com/file2.zip',
  ///       savePath: '${dir.path}/file2.zip',
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'download-file3',
  ///     worker: NativeWorker.httpDownload(
  ///       url: 'https://cdn.example.com/file3.zip',
  ///       savePath: '${dir.path}/file3.zip',
  ///     ),
  ///   ),
  /// ])
  /// .then(TaskRequest(
  ///   // After ALL downloads complete, process them
  ///   id: 'merge-files',
  ///   worker: DartWorker(callbackId: 'mergeDownloads'),
  /// ))
  /// .enqueue();
  /// ```
  ///
  /// ## Example - Multi-Source Data Fetch
  ///
  /// ```dart
  /// final dir = await getApplicationDocumentsDirectory(); // package:path_provider
  /// await NativeWorkManager.beginWithAll([
  ///   TaskRequest(
  ///     id: 'fetch-api1',
  ///     worker: NativeWorker.httpRequest(
  ///       url: 'https://api1.example.com/data',
  ///       method: HttpMethod.get,
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'fetch-api2',
  ///     worker: NativeWorker.httpRequest(
  ///       url: 'https://api2.example.com/data',
  ///       method: HttpMethod.get,
  ///     ),
  ///   ),
  ///   TaskRequest(
  ///     id: 'fetch-api3',
  ///     worker: NativeWorker.httpRequest(
  ///       url: 'https://api3.example.com/data',
  ///       method: HttpMethod.get,
  ///     ),
  ///   ),
  /// ])
  /// .then(TaskRequest(
  ///   id: 'aggregate',
  ///   worker: DartWorker(callbackId: 'aggregateData'),
  /// ))
  /// .then(TaskRequest(
  ///   id: 'upload-results',
  ///   worker: NativeWorker.httpUpload(
  ///     url: 'https://api.example.com/results',
  ///     filePath: '${dir.path}/aggregated.json',
  ///   ),
  /// ))
  /// .enqueue();
  /// ```
  ///
  /// ## Parameters
  ///
  /// **[tasks]** *(required)* - List of tasks to execute in parallel.
  /// - Must not be empty
  /// - All tasks start simultaneously
  /// - Next step waits for ALL to complete
  ///
  /// ## Behavior
  ///
  /// - All initial tasks start at the same time
  /// - Next task in chain waits for ALL initial tasks to complete
  /// - If ANY initial task fails, entire chain stops
  ///
  /// ## When to Use
  ///
  /// ✅ **Use beginWithAll when:**
  /// - You need to fetch from multiple sources before processing
  /// - You want to maximize parallelism from the start
  /// - Initial tasks are independent but results must be combined
  ///
  /// ❌ **Don't use beginWithAll when:**
  /// - Tasks depend on each other - use [beginWith] with `.then()` instead
  /// - You just need parallel tasks with no follow-up - schedule separately
  ///
  /// ## See Also
  ///
  /// - [beginWith] - Start chain with single initial task
  /// - [TaskChainBuilder] - Builder for constructing task chains
  static TaskChainBuilder beginWithAll(List<TaskRequest> tasks) {
    _checkInitialized();
    if (tasks.isEmpty) {
      throw ArgumentError('Tasks list cannot be empty');
    }
    return TaskChainBuilder.internal(tasks);
  }

  static Future<ScheduleResult> _enqueueChain(TaskChainBuilder chain) {
    // Convert DartWorker to DartWorkerInternal for all tasks in the chain
    // (and, on iOS, apply the same heavy-task promotion enqueue() does —
    // this used to be skipped here, leaving a chain-step DartWorker on the
    // short BGAppRefreshTask budget instead of BGProcessingTask).
    final convertedSteps = chain.steps.map((step) {
      return step.map((task) {
        final (resolvedWorker, resolvedConstraints) =
            resolveWorkerForWire(task.worker, task.constraints);
        return {
          'id': task.id,
          'workerClassName': resolvedWorker.workerClassName,
          'workerConfig': resolvedWorker.toMap(),
          'constraints': (resolvedConstraints ?? task.constraints).toMap(),
        };
      }).toList();
    }).toList();

    // Build the chain map with converted steps
    final chainMap = {
      'name': chain.name,
      'constraints': chain.constraints.toMap(),
      'steps': convertedSteps,
    };

    return NativeWorkManagerPlatform.instance.enqueueChain(chainMap);
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // EVENTS & OBSERVABILITY
  // ═══════════════════════════════════════════════════════════════════════════

  /// Stream of task completion events.
  ///
  /// **Recommended:** Use this stream to reactively respond to task completions
  /// instead of polling [getTaskStatus].
  ///
  /// ## Example - Show Notification on Completion
  ///
  /// ```dart
  /// @override
  /// void initState() {
  ///   super.initState();
  ///
  ///   // Listen to task events
  ///   NativeWorkManager.events.listen((event) {
  ///     if (event.success) {
  ///       showNotification(
  ///         title: 'Task Complete',
  ///         body: 'Task ${event.taskId} finished successfully',
  ///       );
  ///     } else {
  ///       showError(
  ///         title: 'Task Failed',
  ///         body: event.message ?? 'Unknown error',
  ///       );
  ///     }
  ///   });
  /// }
  /// ```
  ///
  /// ## Example - Update UI on Upload Complete
  ///
  /// ```dart
  /// class UploadManager {
  ///   StreamSubscription? _eventSub;
  ///
  ///   void startListening() {
  ///     _eventSub = NativeWorkManager.events.listen((event) {
  ///       if (event.taskId.startsWith('upload-')) {
  ///         if (event.success) {
  ///           markUploadComplete(event.taskId);
  ///           refreshUI();
  ///         } else {
  ///           showRetryDialog(event.taskId);
  ///         }
  ///       }
  ///     });
  ///   }
  ///
  ///   void dispose() {
  ///     _eventSub?.cancel();
  ///   }
  /// }
  /// ```
  ///
  /// ## Example - Collect Statistics
  ///
  /// ```dart
  /// int successCount = 0;
  /// int failureCount = 0;
  ///
  /// NativeWorkManager.events.listen((event) {
  ///   if (event.success) {
  ///     successCount++;
  ///   } else {
  ///     failureCount++;
  ///   }
  ///   print('Success: $successCount, Failed: $failureCount');
  /// });
  /// ```
  ///
  /// ## Event Properties
  ///
  /// Each [TaskEvent] contains:
  /// - `taskId` - ID of the completed task
  /// - `success` - true if task succeeded, false if failed
  /// - `message` - Optional error message (only present on failure)
  ///
  /// ## Behavior
  ///
  /// - Emits an event when ANY task completes (success or failure)
  /// - Events are emitted even if app is in background
  /// - Stream is broadcast - multiple listeners supported
  /// - Events are NOT persisted - you won't receive events for tasks
  ///   that completed while app was closed
  ///
  /// ## Platform Notes
  ///
  /// **Android:**
  /// - Events delivered via EventChannel
  /// - Immediate delivery when app is running
  ///
  /// **iOS:**
  /// - Events delivered when app comes to foreground
  /// - May be batched if multiple tasks completed while app was suspended
  ///
  /// ## Common Patterns
  ///
  /// **Filter by task ID prefix:**
  /// ```dart
  /// NativeWorkManager.events
  ///     .where((event) => event.taskId.startsWith('sync-'))
  ///     .listen((event) {
  ///   // Only sync tasks
  /// });
  /// ```
  ///
  /// **Handle only failures:**
  /// ```dart
  /// NativeWorkManager.events
  ///     .where((event) => !event.success)
  ///     .listen((event) {
  ///   logError('Task ${event.taskId} failed: ${event.message}');
  /// });
  /// ```
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** forget to cancel subscriptions (causes memory leaks)
  /// ❌ **Don't** perform heavy work in listener (blocks event stream)
  /// ✅ **Do** use StreamBuilder for UI updates
  /// ✅ **Do** filter events by taskId prefix for organization
  ///
  /// ## See Also
  ///
  /// - [progress] - Stream of progress updates during task execution
  /// - [getTaskStatus] - Query task status on-demand
  static Stream<TaskEvent> get events {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.events;
  }

  /// Stream of task progress updates.
  ///
  /// Get real-time progress updates during task execution. Useful for showing
  /// upload/download progress bars in your UI.
  ///
  /// ## Example - Show Progress Bar
  ///
  /// ```dart
  /// class DownloadProgressWidget extends StatefulWidget {
  ///   final String taskId;
  ///   const DownloadProgressWidget({required this.taskId});
  ///
  ///   @override
  ///   State createState() => _DownloadProgressWidgetState();
  /// }
  ///
  /// class _DownloadProgressWidgetState extends State<DownloadProgressWidget> {
  ///   double _progress = 0.0;
  ///   StreamSubscription? _progressSub;
  ///
  ///   @override
  ///   void initState() {
  ///     super.initState();
  ///     _progressSub = NativeWorkManager.progress
  ///         .where((p) => p.taskId == widget.taskId)
  ///         .listen((progress) {
  ///       setState(() {
  ///         _progress = progress.progress / 100.0;
  ///       });
  ///     });
  ///   }
  ///
  ///   @override
  ///   void dispose() {
  ///     _progressSub?.cancel();
  ///     super.dispose();
  ///   }
  ///
  ///   @override
  ///   Widget build(BuildContext context) {
  ///     return LinearProgressIndicator(value: _progress);
  ///   }
  /// }
  /// ```
  ///
  /// ## Example - Show Upload Speed
  ///
  /// ```dart
  /// double? lastProgress;
  /// DateTime? lastUpdate;
  ///
  /// NativeWorkManager.progress.listen((progress) {
  ///   if (lastProgress != null && lastUpdate != null) {
  ///     final progressDelta = progress.progress - lastProgress!;
  ///     final timeDelta = DateTime.now().difference(lastUpdate!).inSeconds;
  ///
  ///     if (timeDelta > 0) {
  ///       final speed = progressDelta / timeDelta;
  ///       print('Upload speed: ${speed.toStringAsFixed(1)}%/sec');
  ///     }
  ///   }
  ///
  ///   lastProgress = progress.progress;
  ///   lastUpdate = DateTime.now();
  /// });
  /// ```
  ///
  /// ## Progress Properties
  ///
  /// Each [TaskProgress] contains:
  /// - `taskId` - ID of the task reporting progress
  /// - `progress` - Progress value (0-100)
  ///
  /// ## Supported Workers
  ///
  /// Progress updates are available for:
  /// - ✅ `NativeWorker.httpUpload` - Upload progress
  /// - ✅ `NativeWorker.httpDownload` - Download progress
  /// - ❌ `NativeWorker.httpRequest` - No progress (too fast)
  /// - ❌ `NativeWorker.httpSync` - No progress
  /// - ⚠️ `DartWorker` - Only if manually reported in callback
  ///
  /// ## Behavior
  ///
  /// - Progress values range from 0 to 100
  /// - Updates emitted periodically during task execution
  /// - Not all tasks report progress (see Supported Workers above)
  /// - Stream is broadcast - multiple listeners supported
  ///
  /// ## Platform Notes
  ///
  /// **Android:**
  /// - Progress delivered via EventChannel
  /// - Update frequency: ~1 update per second
  ///
  /// **iOS:**
  /// - Progress may not be available for all workers
  /// - Update frequency varies by worker type
  ///
  /// ## Common Pitfalls
  ///
  /// ❌ **Don't** expect progress for all worker types
  /// ❌ **Don't** assume linear progress (may jump or pause)
  /// ❌ **Don't** forget to cancel subscriptions
  /// ✅ **Do** filter by taskId if tracking specific task
  /// ✅ **Do** show indeterminate progress for unsupported workers
  ///
  /// ## See Also
  ///
  /// - [events] - Stream of task completion events
  static Stream<TaskProgress> get progress {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance.progress;
  }

  /// Dart-side helper for feeding task progress into an iOS Live Activity /
  /// Dynamic Island.
  ///
  /// A `taskId`-scoped filter over [progress]; it does not call ActivityKit and
  /// does not wrap the KMP `IosLiveActivityBridge`. Returns an empty stream on
  /// non-iOS platforms — see [IosLiveActivityBridge] for the full contract.
  static const IosLiveActivityBridge iosLiveActivity = IosLiveActivityBridge();

  // ═══════════════════════════════════════════════════════════════════════════
  // DART WORKER REGISTRATION
  // ═══════════════════════════════════════════════════════════════════════════

  /// Register additional Dart workers after initialization.
  ///
  /// ```dart
  /// NativeWorkManager.registerDartWorker(
  ///   'lateWorker',
  ///   (input) async {
  ///     // Worker logic
  ///     return true;
  ///   },
  /// );
  /// ```
  static void registerDartWorker(String id, DartWorkerCallback callback) {
    _dartWorkers[id] = callback;

    final handle = PluginUtilities.getCallbackHandle(callback);
    if (handle == null) {
      throw StateError(
        'Failed to get callback handle for "$id". '
        'Ensure the callback is a top-level or static function, '
        'NOT an anonymous function or instance method.',
      );
    }
    _callbackHandles[id] = handle.toRawHandle();
  }

  /// Unregister a Dart worker.
  static void unregisterDartWorker(String id) {
    _dartWorkers.remove(id);
    _callbackHandles.remove(id);
  }

  /// Check if a Dart worker is registered.
  static bool isDartWorkerRegistered(String id) {
    return _dartWorkers.containsKey(id);
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // OBSERVABILITY
  // ═══════════════════════════════════════════════════════════════════════════

  // ═══════════════════════════════════════════════════════════════════════════
  // TASK GRAPH (DAG)
  // ═══════════════════════════════════════════════════════════════════════════

  /// Schedule a [TaskGraph] (directed acyclic graph) of background tasks.
  ///
  /// Nodes with no dependencies run immediately in parallel.  A node starts
  /// only when **all** its [TaskNode.dependsOn] nodes have succeeded.  If any
  /// node fails, its transitive dependents are cancelled.
  ///
  /// Returns a [GraphExecution] handle whose [GraphExecution.result] future
  /// resolves when the entire graph finishes.
  ///
  /// ```dart
  /// final graph = TaskGraph(id: 'export')
  ///   ..add(TaskNode(id: 'dl-a', worker: HttpDownloadWorker(url: urlA, savePath: pathA)))
  ///   ..add(TaskNode(id: 'dl-b', worker: HttpDownloadWorker(url: urlB, savePath: pathB)))
  ///   ..add(TaskNode(id: 'merge', worker: DartWorker(callbackId: 'merge'),
  ///       dependsOn: ['dl-a', 'dl-b']))
  ///   ..add(TaskNode(id: 'upload', worker: HttpUploadWorker(url: apiUrl, filePath: merged),
  ///       dependsOn: ['merge']));
  ///
  /// final exec = await NativeWorkManager.enqueueGraph(graph);
  /// final result = await exec.result;
  /// print(result.success ? 'Done!' : 'Failed: ${result.failedNodes}');
  /// ```
  ///
  /// **Note:** The graph executor uses [NativeWorkManager.events] for
  /// fan-in synchronization, so the app must be running while the graph
  /// executes. Graphs that must survive app termination should use
  /// independent [enqueue] calls with chain logic instead.
  static Future<GraphExecution> enqueueGraph(TaskGraph graph) {
    _checkInitialized();
    return enqueueTaskGraph(graph);
  }

  /// Configure observability hooks for all background tasks.
  ///
  /// Call after [initialize] to receive callbacks whenever a task starts,
  /// completes, or fails — without manually subscribing to the [events] and
  /// [progress] streams in every widget.
  ///
  /// Calling [configure] again replaces the previous observability config.
  /// Pass `null` to remove the existing config.
  ///
  /// ```dart
  /// NativeWorkManager.configure(
  ///   observability: ObservabilityConfig(
  ///     onTaskStart: (taskId, workerType) {
  ///       analytics.track('bg_task_start', {'type': workerType});
  ///     },
  ///     onTaskComplete: (event) {
  ///       performance.record('task_ok', {'id': event.taskId});
  ///     },
  ///     onTaskFail: (event) {
  ///       crashlytics.log('Task failed: ${event.taskId} — ${event.message}');
  ///     },
  ///   ),
  /// );
  /// ```
  static void configure({ObservabilityConfig? observability}) {
    // Cancel existing observability subscriptions.
    _observabilityEventSub?.cancel();
    _observabilityProgressSub?.cancel();
    _observabilityEventSub = null;
    _observabilityProgressSub = null;

    if (observability == null) return;

    final dispatcher = ObservabilityDispatcher(observability);

    _observabilityEventSub = NativeWorkManagerPlatform.instance.events
        .listen(dispatcher.dispatchEvent);
    _observabilityProgressSub = NativeWorkManagerPlatform.instance.progress
        .listen(dispatcher.dispatchProgress);
  }

  /// Register a remote trigger for background task execution.
  ///
  /// Remote triggers allow your backend to initiate background tasks on
  /// user devices via FCM (Android/iOS) or APNs (iOS).
  ///
  /// Unlike standard tasks, remote triggers are **registered once** and
  /// can then be triggered multiple times from the server by sending a
  /// data message with the matching payload.
  ///
  /// **Zero Flutter Engine overhead:** When a remote trigger is received, the
  /// plugin enqueues the worker directly on the native side. Flutter is
  /// NOT started unless you use a [DartWorker].
  ///
  /// ## Example - Remote Sync
  ///
  /// ```dart
  /// await NativeWorkManager.registerRemoteTrigger(
  ///   source: RemoteTriggerSource.fcm,
  ///   rule: RemoteTriggerRule(
  ///     payloadKey: 'action',
  ///     workerMappings: {
  ///       'sync': NativeWorker.httpSync(
  ///         url: 'https://api.example.com/sync',
  ///         headers: {'Authorization': 'Bearer {{token}}'}, // From payload
  ///       ),
  ///     },
  ///   ),
  /// );
  /// ```
  static Future<void> registerRemoteTrigger({
    required RemoteTriggerSource source,
    required RemoteTriggerRule rule,
  }) async {
    _checkInitialized();
    // Resolve any DartWorker in workerMappings before it reaches native —
    // RemoteTriggerRule.toMap() alone never did this, so a DartWorker mapped
    // here reached native with no callbackHandle and could never be resolved
    // (found by the 2026-09-23 lib/ audit). No Constraints exist on a
    // mapping, so only the worker half of resolveWorkerForWire's result is
    // used.
    final resolvedRule = RemoteTriggerRule(
      payloadKey: rule.payloadKey,
      workerMappings: rule.workerMappings.map(
        (key, worker) => MapEntry(key, resolveWorkerForWire(worker).$1),
      ),
      secretKey: rule.secretKey,
      rejectUnsignedCommands: rule.rejectUnsignedCommands,
    );
    return NativeWorkManagerPlatform.instance.registerRemoteTrigger(
      source: source,
      rule: resolvedRule,
    );
  }

  /// Register a middleware for background tasks.
  ///
  /// Middleware allows you to intercept and modify tasks globally on the
  /// native side.
  ///
  /// ## Example - Global Auth Header
  ///
  /// ```dart
  /// await NativeWorkManager.registerMiddleware(
  ///   HeaderMiddleware(
  ///     headers: {'Authorization': 'Bearer my-token'},
  ///     urlPattern: 'https://api.myapp.com/.*',
  ///   ),
  /// );
  /// ```
  static Future<void> registerMiddleware(Middleware middleware) async {
    _checkInitialized();
    return NativeWorkManagerPlatform.instance
        .registerMiddleware(middleware.toMap());
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // OBSERVABILITY EXTENSIONS
  // ═══════════════════════════════════════════════════════════════════════════

  /// Convenience stub for Sentry integration.
  ///
  /// **⚠️ This method does not call any Sentry SDK.** It only logs to
  /// `debugPrint` so it is useful only as a quick smoke-test.
  ///
  /// For production Sentry integration, implement [WorkManagerLogger] and
  /// wire it up via [ObservabilityConfig.fromLogger]:
  ///
  /// ```dart
  /// class SentryWorkManagerLogger implements WorkManagerLogger {
  ///   @override
  ///   void onTaskStart(String taskId, String workerType) =>
  ///       Sentry.addBreadcrumb(Breadcrumb(message: 'Task started: $taskId'));
  ///
  ///   @override
  ///   void onTaskComplete(TaskEvent event) =>
  ///       Sentry.addBreadcrumb(Breadcrumb(message: 'Task done: ${event.taskId}'));
  ///
  ///   @override
  ///   void onTaskFail(TaskEvent event) =>
  ///       Sentry.captureMessage('Task failed: ${event.taskId}');
  /// }
  ///
  /// NativeWorkManager.configure(
  ///   observability: ObservabilityConfig.fromLogger(SentryWorkManagerLogger()),
  /// );
  /// ```
  @Deprecated(
    'useSentry() does not call the Sentry SDK. '
    'Implement WorkManagerLogger and use ObservabilityConfig.fromLogger() instead.',
  )
  static void useSentry({bool addBreadcrumbs = true, dynamic sentryInstance}) {
    configure(
      observability: ObservabilityConfig(
        onTaskStart: addBreadcrumbs
            ? (id, type) =>
                debugPrint('[native_workmanager] task started: $id ($type)')
            : null,
        onTaskComplete: addBreadcrumbs
            ? (e) => debugPrint('[native_workmanager] task done: ${e.taskId}')
            : null,
        onTaskFail: (e) => debugPrint(
            '[native_workmanager] task FAILED: ${e.taskId} — ${e.message}'),
      ),
    );
  }

  /// Convenience stub for Firebase Analytics / Crashlytics integration.
  ///
  /// **⚠️ This method does not call any Firebase SDK.** It only logs to
  /// `debugPrint` so it is useful only as a quick smoke-test.
  ///
  /// For production Firebase integration, implement [WorkManagerLogger] and
  /// wire it up via [ObservabilityConfig.fromLogger]:
  ///
  /// ```dart
  /// class FirebaseWorkManagerLogger implements WorkManagerLogger {
  ///   @override
  ///   void onTaskStart(String taskId, String workerType) =>
  ///       FirebaseAnalytics.instance.logEvent(
  ///         name: 'bg_task_start',
  ///         parameters: {'task_id': taskId, 'worker': workerType},
  ///       );
  ///
  ///   @override
  ///   void onTaskComplete(TaskEvent event) =>
  ///       FirebaseAnalytics.instance.logEvent(
  ///         name: 'bg_task_success',
  ///         parameters: {'task_id': event.taskId},
  ///       );
  ///
  ///   @override
  ///   void onTaskFail(TaskEvent event) =>
  ///       FirebaseCrashlytics.instance.recordError(
  ///         event.message ?? 'Unknown',
  ///         null,
  ///         reason: 'Background task failed: ${event.taskId}',
  ///       );
  /// }
  ///
  /// NativeWorkManager.configure(
  ///   observability: ObservabilityConfig.fromLogger(FirebaseWorkManagerLogger()),
  /// );
  /// ```
  @Deprecated(
    'useFirebase() does not call the Firebase SDK. '
    'Implement WorkManagerLogger and use ObservabilityConfig.fromLogger() instead.',
  )
  static void useFirebase({
    bool logToAnalytics = true,
    bool logToCrashlytics = true,
  }) {
    configure(
      observability: ObservabilityConfig(
        onTaskStart: logToAnalytics
            ? (id, type) => debugPrint(
                '[native_workmanager] Firebase: bg_task_start $id $type')
            : null,
        onTaskComplete: logToAnalytics
            ? (e) => debugPrint(
                '[native_workmanager] Firebase: bg_task_success ${e.taskId}')
            : null,
        onTaskFail: (e) {
          if (logToAnalytics) {
            debugPrint(
                '[native_workmanager] Firebase: bg_task_fail ${e.taskId} — ${e.message}');
          }
          if (logToCrashlytics) {
            debugPrint(
                '[native_workmanager] Firebase Crashlytics: task failed: ${e.taskId}');
          }
        },
      ),
    );
  }

  /// Report a task event manually for testing purposes.
  @visibleForTesting
  static void reportTestEvent(TaskEvent event) {
    NativeWorkManagerPlatform.instance.reportTestEvent(event);
  }

  /// Report a task progress manually for testing purposes.
  @visibleForTesting
  static void reportTestProgress(TaskProgress progress) {
    NativeWorkManagerPlatform.instance.reportTestProgress(progress);
  }
}
