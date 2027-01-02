# native_workmanager Roadmap

Our mission is to provide the most robust, efficient, and secure background execution engine for Flutter.

## 🔜 Planned (v1.12.0)

Picked on 2026-12-25 from a review of this file against the code and the released versions.

- **iOS TLS pinning for RSA keys** — the RSA-2048 header was wrong and RSA-3072 had none, so a
  correctly pinned RSA host refused every connection; only the leaf was checked. *(done on
  `release/v1.12.0`.)*
- **Device tests that say why they failed** — the nightly `Device tests` workflow failed 19 of
  19 runs with `unknown failure` for every group, because `scripts/run_device_groups.py`
  dropped the `flutter test` output whenever it had no `[E]` line.
- **Expose the kmpworkmanager 3.4.0 surface still missing in Dart** — `deadline`,
  `ExistingTaskPolicy.update` and `cancelByWorkerClass` *(done on `release/v1.12.0`)*; see the
  list below for what stays open and why.
- **Android 16/17 and iOS 26** — Android 17's memory limiter can kill the process that hosts a
  `DartWorker`'s Flutter engine, and Android 16 puts jobs that run beside a foreground service
  under the job quota; neither is visible from Dart today. iOS 26's `BGContinuedProcessingTask`
  fits user-started uploads and exports. *(done on `release/v1.12.0`: `recentProcessExits()`,
  `Constraints.iosContinuedProcessing`, Android 16 quota notes in `doc/ANDROID_SETUP.md`.)*
  Still open: `compileSdk 37` once AGP and Flutter support it, and a device run of continued
  processing on iOS 26 (verified on iOS 27.2 only).
- **kmpworkmanager 3.5.2** — many iOS chain and task reliability fixes. *(done on
  `release/v1.12.0`. Moved to 3.5.3 in 1.12.2.)*
- **Push the iOS graph-node stagger into the bridge.** `TaskGraph` adds a 1-second delay to
  each node on iOS to work around BGTaskScheduler dropping back-to-back submissions
  (`_iosNodeSubmissionStagger`). It is a platform detail sitting in Dart domain logic.

Still open from earlier plans:
- **A RAM instrument for the benchmark harness.** There is still no memory measurement, which
  is why no memory claim is published.
- **GitHub Actions has not run since 2026-11-26.** 1.11.0 and 1.11.1 were released without CI;
  the cause is on the account, not in the workflows.

Closed since the v1.7.0 plan was written:
- `FileSystemWorker` completion events on Android (#62) — a 1.6.0 regression, fixed in 1.6.1.
- Testing against the declared minimum Flutter — the floor is `>=3.47.0` and CI uses 3.47.5
  from `.fvmrc`, so CI tests the floor's minor version.
- The benchmark-harness audit (v1.6.x).

---

## ✅ Completed (v1.8.x – v1.11.x)
- **v1.11.0 / v1.11.1:** iOS watchdog crash (`0x8BADF00D`) on a background launch before first
  unlock (#102); minimum Flutter 3.47; `material_ui` import, back to 160/160 pub points.
- **v1.10.x:** Android Dart-engine start-up timeout is a failure with retries, not a silent
  cancellation (#95); foreground promotion shares the `maxConcurrentTasks` permit;
  `RemoteTriggerRule.rejectUnsignedCommands`.
- **v1.9.0:** remote-trigger signature v2 with timestamp and nonce; `maxConcurrentTasks`
  actually enforced on both platforms (#84); prompt cancellation of `WebSocketWorker` and
  `ParallelHttpUploadWorker` on Android.
- **v1.8.x:** opt-in TLS certificate pinning and kmpworkmanager 3.5.0 (1.8.0); `onStopped`
  hook for `DartWorker` cancellation (#75); built-in Kotlin support (#76); a `lib/` audit with
  `moveToSharedStorage` path-traversal and iOS `existingPolicy` fixes (1.8.3).

---

## ✅ Completed (v1.6.x)
- **v1.6.0 removed every unmeasured performance claim from the docs.** The comparison tables
  carried a `~2 MB` RAM figure, a `< 50 ms` startup figure and a `100% Guaranteed` survival
  claim — for this package *and* for four competitors — none produced by a run anyone could
  reproduce. Running this project's own harness reports 698 ms and 794 ms against that
  `< 50 ms`, which is the whole argument. Numbers removed rather than restated; tables now carry
  dated capability rows only. First run recorded under `benchmark/results/`, labelled as a
  simulator run and explicitly not a performance claim. See §5.2 of `doc/BEST_PRACTICES.md`.
- **v1.6.0 battery-restriction diagnostics (Android):** the most common real-world reason a
  periodic task runs late is the OS, or the OEM, deferring it, and there was no way to see
  that from Dart. `batteryRestriction()` reports the stock-Android
  exemption state, `Build.MANUFACTURER`, and whether the settings screen actually resolves;
  `openBatteryOptimizationSettings()` is the no-permission route;
  `requestDisableBatteryOptimization()` is the direct dialog, which returns `missingPermission`
  unless the **host** app declares the Play-restricted permission itself (the plugin never
  will — `ManifestGuardTest` guards it). No per-OEM settings deep links: those activities are
  undocumented and rename between firmware builds, so `manufacturer` is passed up raw for the
  app to act on. Verified on Pixel 6 Pro (Android 17) and iPhone 16 Pro simulator; the
  permission-present/absent branches are covered by Robolectric, which a single device cannot
  produce.
- **v1.6.0 kmpworkmanager 3.4.1 engine bump:** no Dart API change *from the bump itself* — its
  value is entirely in the core. Android exact alarms actually execute their worker for the first time (the default
  `AlarmReceiver` used to log the alarm and stop), exact-alarm tasks survive a mid-run process
  kill, `KmpHeavyWorker` retries a transient foreground-service denial instead of dropping the
  task, and two overflow-file leaks are closed. iOS gets `ExistingPolicy.keep` working for
  dynamic task ids, no more chain-progress regression on a failed flush, constraint enforcement
  (`requiresUnmeteredNetwork` / charging / battery-not-low) and backoff timing for *standalone*
  tasks rather than chain steps only, and atomic metadata writes. One behaviour regression to
  watch for: expedited work is now gated on `TaskPriority`, so plugin `enqueue()` tasks (always
  `NORMAL`) are no longer blanket-expedited on Android.
  - Bridge fix forced by the bump: an inverted `TaskTrigger.windowed` window now throws at
    construction upstream, which on iOS is an uncatchable Kotlin exception crossing into Swift.
    `KMPSchedulerBridge` rejects it first — see `kmp_341:` in `device_integration_test.dart`.

### Not yet exposed in Dart (follow-up)
kmpworkmanager 3.4.0 shipped a WorkManager-parity API surface. Status in this plugin:
- **Task tags + `cancelByTag(tag)`** — available: the plugin keeps its own tag index
  (`NativeWorkManager.cancelByTag`). `cancelByWorkerClass(name)` — available since 1.12.0.
- **Per-task deadline** — available since 1.12.0 for one-time tasks (`enqueue(deadline:)`,
  `ScheduleResult.deadlineAlreadyPassed`, `TaskEvent.isDeadlineExceeded`). Enforced by the
  plugin itself, not kmpworkmanager's `deadlineMs`: the plugin schedules one-time and periodic
  work directly (WorkManager on Android, its own `Task`/BGTask path on iOS), and kmpworkmanager's
  Android guard reports a skipped task as a success. Not yet for chain steps.
- **Chain `mergeOutputFromPreviousStep`** — deferred. Chains are run by this plugin
  (`ChainHelper` on Android, the chain executor in `NativeWorkmanagerPlugin+Execution.swift`
  on iOS), not by kmpworkmanager's `TaskChain`, so the kmpworkmanager flag does nothing here.
  A plugin-side merge needs a design first: built-in workers take typed config keys, custom
  workers take one JSON string, and a parallel step has several outputs to merge.
  `{{taskId.outputKey}}` placeholders remain the hand-off.
- **`ExistingPolicy.UPDATE`** — available since 1.12.0 as `ExistingTaskPolicy.update`.
- **HMAC request signing + token refresh on 401** — available through the plugin's own
  `RequestSigning` and `TokenRefreshConfig` on the HTTP workers.

---

## ✅ Completed (v1.5.x)
- **v1.5.0 Live Activity progress filter, SwiftUI @main detection & kmpworkmanager 3.3.1:**
  - **`NativeWorkManager.iosLiveActivity`:** a `taskId`-scoped filter over the existing progress
    stream, so an iOS Live Activity can subscribe to just the task it renders. A Dart-side
    convenience helper — it does not call ActivityKit and does not wrap the KMP
    `IosLiveActivityBridge`; driving the `Activity<Attributes>` stays app-side.
  - **SwiftUI `@main` Detection:** `dart run native_workmanager:setup` validates SwiftUI `@main` lifecycle and `@UIApplicationDelegateAdaptor` configuration.
  - **Pub Score 160/160:** Fixed `@visibleForTesting` member exposure in testing library, restoring 160/160 pub points.
  - **kmpworkmanager core upgraded 3.2.0 → 3.3.1:** spans two upstream releases — 3.3.0 drops Koin
    (breaking for apps relying on it transitively) and fixes silently-dropped iOS execution
    history; 3.3.1 fixes iOS single-task persistence, a wall-clock duration bug, and an iOS
    filename path-traversal gap.

---

## ✅ Completed (v1.3.x)
- **v1.3.2 iOS UIScene Lifecycle Compatibility (Issue #36):**
  - Fixed a startup crash (`NSInternalInconsistencyException`) on apps using the Flutter 3.38+ UIScene template, where plugin registration runs after `didFinishLaunching` — too late for `BGTaskScheduler.register`.
  - BGTask launch handlers now register in an ObjC `+load` hook (`NWMBGTaskRegistrar`), always inside the launch window, on both the legacy and UIScene templates — no user setup required.
  - Closes out the registration-hook and reference-app work promised (but not delivered) in Issue #16.
  - `kmpworkmanager` core upgraded 2.5.1 → 3.0.1, fixing an expedited-task crash on Android 8–11 (API 26–30).
- **v1.3.0 "Zero-Config" Developer Experience** — both items below shipped:
  - **Android Auto-Init:** `androidx.startup` `Initializer` (`NativeWorkManagerInitializer`) runs before `Application.onCreate()` — no custom `Application` class or manifest edits needed for `DartWorker`.
  - **Unified CLI Setup Tool:** `dart run native_workmanager:setup` patches `AndroidManifest.xml` and `Info.plist` (`BGTaskSchedulerPermittedIdentifiers`) automatically. The iOS `+load` registration piece originally scoped as a CLI injection ships instead as a built-in plugin mechanism (v1.3.2) — simpler and always-on, no CLI step required.

---
## ✅ Completed (v1.2.x)
- **v1.2.6 Industrial Reliability & FGS Bypass:**
  - **Foreground Service (FGS) Support (Android)**: Bypass Android 12+ background restrictions for heavy tasks with prioritized notifications.
  - **Locked Device Support (Android)**: Optimized task execution during Doze mode via Expedited Work mapping.
  - **Swift Concurrency Stability (iOS)**: Eliminated database deadlocks by migrating to serial dispatch queues.
  - **iOS Scheduling Reliability**: Tuned internal delays to ensure consistent `BGTaskScheduler` enqueuing.
  - **Platform-Aware Test Suite**: Comprehensive integration tests with automatic simulator detection and isolation.
- **v1.2.3 Critical Core Stability:** 
...
  - Bypassed Android's 10KB WorkManager payload limit via automated secure file spilling (`wm_spill_*.json`).
  - Fixed iOS URLSession background file loss with synchronous blocking moves.
  - Eliminated iOS `BGTaskScheduler` starvation and race conditions via `TaskCompletionGuard`.
  - Full I/O interruption support: `worker.stop()` now drops mid-flight network connections on cancel.
  - Added `initialDelay` and `runImmediately` support for Periodic Tasks.
  - Advanced Security: Strict validation against Null Byte Injection, Path Traversal (`..`), and Shell Injection.
- **Android Cold-Start Persistence:** `DartWorker` execution reliably survives app kills and restores automatically.
- **Advanced Remote Trigger (FCM/APNs):** Enqueue complete Task Chains and Offline Queues via silent push without waking the Flutter Engine.
- **HMAC Security:** Robust HMAC SHA-256 signature verification for remote triggers.
- **Real-Time Observability & Middleware:** DevTools extension real-time visualizer and global interceptors.
- **Code Generation (`native_workmanager_gen`):** Generate type-safe enqueue wrappers via `@WorkerCallback` annotations.
- **Selective Plugin Registration:** Explicit opt-in flag `registerPlugins` to control background engine memory footprint.

---

## 🧩 Phase 2: Ecosystem, Templates & Integrations

- [x] **SwiftUI `@main` App Support** — shipped in v1.5.0. `dart run native_workmanager:setup` detects a SwiftUI `@main` App and reports whether `@UIApplicationDelegateAdaptor(AppDelegate.self)` is wired.
- [ ] **Native Offline Queue Engine:** Built-in declarative pattern for queuing tasks while
  offline with automatic file/database-backed retry. Kept because it is engine work — it
  belongs below the Dart API, where this project's advantage actually lives.

---

## 🧊 Deliberately deferred

Not "someday" items — decisions, with the reason recorded so they do not quietly creep back
in. All of them were previously listed as planned work.

- **Cross-integration adapters** (`NativeDioAdapter`, FirebaseStorage, Hive/Isar sync).
  A Dio adapter is a couple of hundred lines of glue: it is the most copyable thing this
  project could build, and each adapter is a permanent maintenance obligation tracking
  somebody else's API. Adapters belong in separate packages — ideally other people's.
- **"Plug & Play" templates repository** (photo backup, offline chat queue, video download).
  Same objection, plus templates rot faster than APIs do. The example app already
  demonstrates the patterns; a template that silently goes stale is worse than none.
- **Desktop support** (Windows, macOS, Linux). Roughly triples the platform surface for a
  single maintainer, and the whole premise of this package — OS-level deferred execution
  that survives process death — barely exists on desktop, where a plain background isolate
  is usually the right answer.
- **Cloud coordination** (cross-device task status and dependency resolution). Needs server
  infrastructure and an operational commitment this project has explicitly decided not to
  take on.
- **Enterprise rate limiting** (multi-tenant bandwidth/concurrency control). No demand
  signal: not one issue or discussion has asked for it.

If someone opens an issue asking for one of these with a concrete use case, that is new
evidence and the decision can be revisited. Absent that, breadth is the wrong bet here.

---

## 📏 How this project measures itself

An earlier version of this file tracked pub.dev likes, GitHub stars, weekly downloads and
"Enterprise Users". Those targets were written before the July 2026 audit, which concluded
that this is a **portfolio and personal-brand project, explicitly not a commercial one**.
Steering by adoption metrics under that decision pushes every prioritisation the wrong way:
it rewards breadth (adapters, templates, desktop) when what a portfolio is judged on is
depth and rigour. So the targets are gone.

What is worth holding this project to instead:

| | Standard |
| :--- | :--- |
| **Claims** | Every quantitative claim in the docs is backed by a recorded run with device, OS build and date attached — or it is not published. Runs are kept in `benchmark/results/`, which is git-ignored, so they are not in this repository yet. Nothing is asserted about another package that has not been measured here. |
| **Evidence** | A published measurement history across a real device matrix, growing over time. This is the one asset a competitor cannot fork along with the MIT source. |
| **Correctness** | Every bug fix that crosses a platform bridge carries a device test that fails if the bridge stops forwarding — see the Issue #30 and Issue #26 rules in `CLAUDE.md`. |
| **Honesty about limits** | Known-broken and unmeasured things are written down (see §5.2 of `doc/BEST_PRACTICES.md`), not omitted. |
| **pub.dev score** | 160/160 — kept, because it measures documentation and API hygiene rather than popularity. |

The one number still worth watching is **bus factor**, currently 1. The July 2026 audit
raised it and the governance section in `CONTRIBUTING.md` was written in response, but the
action item it names — granting a second person repository access — is still open. It caps
everything else on this list.
