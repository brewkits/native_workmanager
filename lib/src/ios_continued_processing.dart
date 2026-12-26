import 'package:flutter/foundation.dart';

/// Runs a one-time task as an iOS 26 continued processing task
/// (`BGContinuedProcessingTask`). Set it on `Constraints.iosContinuedProcessing`.
///
/// For work the user just started and is waiting on, such as an export or an
/// upload of their photos: the task keeps running after the user leaves the
/// app, and iOS shows [title], [subtitle] and the task's progress in a system
/// Live Activity, where the user can also cancel it. Progress the worker
/// reports (`TaskProgress`) drives that indicator.
///
/// Only used when all of these hold, otherwise the task runs as before (in the
/// app process, as long as iOS keeps the app alive):
/// - iOS 26 or later, built with Xcode 26 or later;
/// - a one-time trigger with no initial delay;
/// - the app is in the foreground at `enqueue()` (iOS refuses the request
///   otherwise);
/// - `Info.plist` lists `$(PRODUCT_BUNDLE_IDENTIFIER).continued.*` in
///   `BGTaskSchedulerPermittedIdentifiers` (`dart run native_workmanager:setup`
///   adds it).
///
/// iOS may still end the task early under resource pressure, and it ends the
/// tasks that report little or no progress first. A cancel from the Live
/// Activity cancels the task like `NativeWorkManager.cancel()`: the worker is
/// stopped and the stored status becomes cancelled. Do not wait for a
/// `TaskEvent`. iOS may also terminate a
/// backgrounded app right after the task completes, so persist what you need
/// inside the worker.
///
/// Ignored on Android, where a foreground service
/// (`Constraints.foregroundNotificationConfig`) is the equivalent.
///
/// Added in 1.12.0.
@immutable
class IosContinuedProcessing {
  /// Creates the options. [title] and [subtitle] are shown to the user.
  const IosContinuedProcessing({
    required this.title,
    required this.subtitle,
    this.failIfBusy = false,
  });

  /// Reads the map that [toMap] writes.
  factory IosContinuedProcessing.fromMap(Map<String, dynamic> map) =>
      IosContinuedProcessing(
        title: map['title'] as String? ?? '',
        subtitle: map['subtitle'] as String? ?? '',
        failIfBusy: map['failIfBusy'] as bool? ?? false,
      );

  /// Localized title of the system progress UI, for example "Exporting video".
  final String title;

  /// Localized subtitle, for example the file name.
  final String subtitle;

  /// `true`: if iOS cannot start the task right away, the request fails and
  /// the task runs in-process instead (`BGContinuedProcessingTaskRequest`
  /// strategy `.fail`). `false` (default): iOS queues it until it can run it
  /// (`.queue`).
  final bool failIfBusy;

  /// Wire format for the platform channel.
  Map<String, dynamic> toMap() => {
        'title': title,
        'subtitle': subtitle,
        'failIfBusy': failIfBusy,
      };

  @override
  bool operator ==(Object other) =>
      other is IosContinuedProcessing &&
      other.title == title &&
      other.subtitle == subtitle &&
      other.failIfBusy == failIfBusy;

  @override
  int get hashCode => Object.hash(title, subtitle, failIfBusy);
}
