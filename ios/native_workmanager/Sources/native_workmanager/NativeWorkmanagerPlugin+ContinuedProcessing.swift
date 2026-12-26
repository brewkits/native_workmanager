import Flutter
import Foundation
import BackgroundTasks

// Glue between handleEnqueue and ContinuedProcessingManager (iOS 26), 1.12.0.
extension NativeWorkmanagerPlugin {

    /// Starts `taskId` as a continued processing task when its constraints ask for one and
    /// this OS can run it. Returns `false` when it did not, so the caller runs the task on
    /// the in-process path exactly as before.
    func startAsContinuedProcessingIfRequested(
        taskId: String,
        workerClassName: String,
        workerConfig: [String: Any],
        constraintsMap: [String: Any]?,
        qos: String,
        retryConfig: RetryConfig,
        deadline: Date?
    ) -> Bool {
        guard let options = constraintsMap?["continuedProcessing"] as? [String: Any] else { return false }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let title = (options["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? taskId
            let subtitle = options["subtitle"] as? String ?? ""
            let failIfBusy = options["failIfBusy"] as? Bool ?? false
            let dartExecutionId = workerClassName == "DartCallbackWorker" ? UUID().uuidString : nil

            return ContinuedProcessingManager.shared.submit(
                taskId: taskId,
                title: title,
                subtitle: subtitle,
                failIfBusy: failIfBusy
            ) { [weak self] bgTask in
                guard let self else {
                    bgTask.setTaskCompleted(success: false)
                    return
                }
                // The user cancelled from the Live Activity, or iOS is reclaiming resources:
                // stop the worker the way cancel(taskId) does. executeWorkerSync then returns
                // and the work closure below completes the BGTask.
                bgTask.expirationHandler = { [weak self] in
                    NativeLogger.d("ContinuedProcessing: '\(taskId)' expired or cancelled by the user")
                    DartTaskCancellationRegistry.shared.markCancelled(taskId)
                    self?.stateQueue.async(flags: .barrier) {
                        self?.activeTasks[taskId]?.cancel()
                        self?.workers[taskId]?.stop()
                        self?.taskStates[taskId] = .cancelled
                    }
                    self?.taskStore?.updateStatus(taskId: taskId, status: "cancelled")
                }
                self.replaceActiveTask(taskId: taskId, dartExecutionId: dartExecutionId) { [weak self] preMintedExecutionId in
                    guard let self else {
                        bgTask.setTaskCompleted(success: false)
                        return
                    }
                    let outcome = await self.executeWorkerSync(
                        taskId: taskId,
                        workerClassName: workerClassName,
                        workerConfig: workerConfig,
                        qos: qos,
                        retryConfig: retryConfig,
                        preMintedExecutionId: preMintedExecutionId,
                        deadline: deadline
                    )
                    ContinuedProcessingManager.shared.finish(taskId: taskId, task: bgTask, success: outcome.success)
                }
            }
        }
        #endif
        return false
    }
}
