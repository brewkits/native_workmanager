import Foundation
import BackgroundTasks
// See BGTaskSchedulerManager.swift for why this import is conditional.
#if canImport(native_workmanager_objc)
import native_workmanager_objc
#endif

/// iOS 26 continued processing tasks (`BGContinuedProcessingTask`), 1.12.0.
///
/// A one-time task the user started can opt in with `Constraints.iosContinuedProcessing`.
/// It is then submitted as a `BGContinuedProcessingTaskRequest`: iOS runs it while the app is
/// in the background, shows its title, subtitle and progress in a system Live Activity, and
/// lets the user cancel it there. The worker itself runs exactly as on the in-process path
/// (`executeWorkerSync`); this type only owns the BGTask around it.
///
/// Each task gets its own identifier under the `Info.plist` wildcard
/// `<host bundle id>.continued.*` (Apple requires the submitting app's bundle ID as the prefix,
/// see `BGTaskRequest.h`), because BGTaskScheduler keeps one request per
/// identifier and these handlers may be registered after launch (unlike BGProcessingTask).
///
/// Everything that names an iOS 26 type is behind `#if compiler(>=6.2)` (Xcode 26) and
/// `@available(iOS 26.0, *)`, so the plugin still builds with older Xcode and runs on older iOS.
final class ContinuedProcessingManager {
    static let shared = ContinuedProcessingManager()

    static let identifierPrefix = (Bundle.main.bundleIdentifier ?? "") + ".continued."
    static let wildcardIdentifier = identifierPrefix + "*"

    private let lock = NSLock()
    /// taskId → the BGContinuedProcessingTask currently running it (typed as AnyObject so this
    /// stored property compiles without the iOS 26 SDK).
    private var running: [String: AnyObject] = [:]

    /// A BGTaskScheduler identifier for `taskId`: reverse-DNS characters only.
    static func identifier(for taskId: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(String.UnicodeScalarView(taskId.unicodeScalars.map {
            allowed.contains($0) ? $0 : "_"
        }))
        return identifierPrefix + safe
    }

    /// Whether this build and OS can run continued processing tasks at all.
    static var isSupported: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { return true }
        #endif
        return false
    }

    #if compiler(>=6.2)
    /// Registers a handler for `taskId` and submits the request. Returns `false` when iOS
    /// refused (identifier not permitted, app not in the foreground, too many requests):
    /// the caller then runs the task in-process as before.
    @available(iOS 26.0, *)
    func submit(
        taskId: String,
        title: String,
        subtitle: String,
        failIfBusy: Bool,
        onLaunch: @escaping (BGContinuedProcessingTask) -> Void
    ) -> Bool {
        let identifier = Self.identifier(for: taskId)
        let registered = NWMBGTaskRegistrar.registerDynamicIdentifier(
            identifier,
            permittedWildcard: Self.wildcardIdentifier
        ) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            self?.lock.lock()
            self?.running[taskId] = task
            self?.lock.unlock()
            onLaunch(task)
        }
        guard registered else { return false }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = failIfBusy ? .fail : .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            NativeLogger.d("ContinuedProcessing: submitted '\(identifier)'")
            return true
        } catch {
            NativeLogger.e("ContinuedProcessing: submit failed for '\(taskId)': \(error.localizedDescription)")
            return false
        }
    }

    /// Mirrors a worker's progress (0-100) into the system progress UI. iOS ends the tasks
    /// that show the least progress first, so every report counts.
    @available(iOS 26.0, *)
    func reportProgress(taskId: String, percent: Int) {
        lock.lock()
        let task = running[taskId] as? BGContinuedProcessingTask
        lock.unlock()
        guard let task else { return }
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = Int64(max(0, min(100, percent)))
    }

    /// Completes `task` once. Takes the task, not the taskId, so a replaced execution cannot
    /// complete the BGTask of the one that replaced it.
    @available(iOS 26.0, *)
    func finish(taskId: String, task: BGContinuedProcessingTask, success: Bool) {
        lock.lock()
        if running[taskId] === task { running.removeValue(forKey: taskId) }
        lock.unlock()
        task.setTaskCompleted(success: success)
    }
    #endif

    /// Whether `taskId` is running as a continued processing task right now.
    func isRunning(taskId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running[taskId] != nil
    }
}
