import Flutter
import UIKit
import KMPWorkManager

// MARK: - Task Execution
// Separated from NativeWorkmanagerPlugin.swift to reduce God Object complexity.
// Contains chain execution, worker dispatch, retry logic, and QoS mapping.

extension NativeWorkmanagerPlugin {

    // MARK: - Chain Resume

    /// Resume incomplete chains that were interrupted by app kill
    func resumePendingChains() async {
        NativeLogger.d("Checking for pending chains to resume...")

        do {
            // Cleanup old/completed chains first
            try await chainStateManager.cleanupOldStates()

            // Load resumable chains
            let resumableChains = try await chainStateManager.loadResumableChains()

            if resumableChains.isEmpty {
                NativeLogger.d("No pending chains to resume")
                return
            }

            NativeLogger.d("Found \(resumableChains.count) chain(s) to resume")

            // Resume each chain
            for chainState in resumableChains {
                NativeLogger.d("Resuming chain '\(chainState.chainId)'")
                NativeLogger.d("  Progress: Step \(chainState.currentStep + 1)/\(chainState.totalSteps)")

                // Wrap resumption in a UIBackgroundTask to extend background time
                let taskId = UIApplication.shared.beginBackgroundTask(withName: "ResumingChain_\(chainState.chainId)") { [weak self] in
                    self?.stopAllWorkers()
                }
                
                await resumeChain(chainState: chainState)
                
                UIApplication.shared.endBackgroundTask(taskId)
            }
        } catch {
            NativeLogger.d("Error resuming chains: \(error)")
        }
    }

    /// Resume a specific chain from saved state
    func resumeChain(chainState: ChainStateManager.ChainState) async {
        let chainId = chainState.chainId
        let startStep = chainState.currentStep
        let steps = chainState.steps

        NativeLogger.d("Resuming chain '\(chainId)' from step \(startStep + 1)")

        // Execute remaining steps
        for stepIndex in startStep..<steps.count {
            // Check cancellation
            guard !Task.isCancelled else { return }
            
            let stepTasks = steps[stepIndex]
            NativeLogger.d("Chain '\(chainId)' - Step \(stepIndex + 1)/\(steps.count)")

            // Get previous step's result for data flow
            let previousStepData = try? await chainStateManager.getPreviousStepResult(
                chainId: chainId,
                currentStepIndex: stepIndex
            )

            // Execute tasks in the step
            var stepSucceeded = false
            // issue_57: namespaced "<taskId>.<key>" and merged across parallel tasks — see
            // mergeStepResult() for why (flat unprefixed keys never matched the documented
            // {{taskId.outputKey}} syntax, and parallel tasks used to overwrite each other).
            var stepResultData: [String: Any] = [:]

            // iOS 15 (Swift 5.5) compat: DartCallbackWorker tasks must run
            // sequentially (see executeChain for rationale).
            let hasDartCallback = stepTasks.contains {
                $0.workerClassName == "DartCallbackWorker"
            }

            if hasDartCallback {
                var allSucceeded = true
                for task in stepTasks {
                    let taskId = task.taskId
                    let workerClassName = task.workerClassName
                    var workerConfig: [String: Any] = task.workerConfig.mapValues { $0.value }
                    if let previousData = previousStepData {
                        workerConfig = substitutePlaceholders(config: workerConfig, data: previousData)
                    }
                    let taskResult = await executeWorkerSync(
                        taskId: taskId,
                        workerClassName: workerClassName,
                        workerConfig: workerConfig,
                        qos: "background"
                    )
                    if !taskResult.success {
                        allSucceeded = false
                    } else if let data = taskResult.data {
                        mergeStepResult(&stepResultData, taskId: taskId, data: data)
                    }
                }
                stepSucceeded = allSucceeded
            } else {
                await withTaskGroup(of: (String, WorkerResult).self) { group in
                    for task in stepTasks {
                        let taskId = task.taskId
                        let workerClassName = task.workerClassName
                        var workerConfig: [String: Any] = task.workerConfig.mapValues { $0.value }
                        if let previousData = previousStepData {
                            workerConfig = substitutePlaceholders(config: workerConfig, data: previousData)
                        }
                        group.addTask {
                            let result = await self.executeWorkerSync(
                                taskId: taskId,
                                workerClassName: workerClassName,
                                workerConfig: workerConfig,
                                qos: "background"
                            )
                            return (taskId, result)
                        }
                    }
                    var allSucceeded = true
                    for await (taskId, taskResult) in group {
                        if !taskResult.success {
                            allSucceeded = false
                        } else if let data = taskResult.data {
                            mergeStepResult(&stepResultData, taskId: taskId, data: data)
                        }
                    }
                    stepSucceeded = allSucceeded
                }
            }

            // If step failed, stop and mark as failed
            if !stepSucceeded {
                NativeLogger.d("Chain '\(chainId)' failed at step \(stepIndex + 1)")
                try? await chainStateManager.markChainFailed(chainId: chainId)
                return
            }

            // Step completed - save result data and progress
            do {
                try await chainStateManager.saveStepResult(
                    chainId: chainId,
                    stepIndex: stepIndex,
                    resultData: stepResultData.isEmpty ? nil : stepResultData
                )
                try await chainStateManager.advanceToNextStep(chainId: chainId)
            } catch {
                NativeLogger.d("Failed to save chain progress: \(error)")
            }
        }

        // All steps completed
        try? await chainStateManager.markChainCompleted(chainId: chainId)
    }

    // MARK: - Chain Execution

    /// Execute a task chain sequentially.
    func executeChain(
        chainCancelId: String,
        steps: [[Any]],
        chainName: String?,
        constraintsMap: [String: Any]?,
        qos: String,
        onEnqueued: (() -> Void)? = nil
    ) async {
        // Wrap in UIBackgroundTaskIdentifier to extend background time (up to 3 minutes)
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "NativeWorkManagerChain_\(chainCancelId)") { [weak self] in
            NativeLogger.w("Chain background task for '\(chainCancelId)' expired! Stopping all workers.")
            self?.stopAllWorkers()
        }
        
        defer {
            UIApplication.shared.endBackgroundTask(bgTask)
        }

        let chainId = "\(chainName ?? "chain")_\(UUID().uuidString)"

        // Create initial chain state
        do {
            let initialState = try ChainStateManager.createInitialState(
                chainId: chainId,
                chainName: chainName,
                stepsData: steps
            )
            try await chainStateManager.saveChainState(initialState)
            // Notify Dart only after state is persisted to SQLite
            onEnqueued?()
        } catch {
            NativeLogger.d("Failed to create chain state: \(error)")
            // If persistence fails, notify anyway so the chain can at least try to run in-memory
            onEnqueued?()
        }

        // Execute chain steps
        for (stepIndex, stepData) in steps.enumerated() {
            // Honour cancellation between steps.
            guard !Task.isCancelled else {
                NativeLogger.d("Chain '\(chainCancelId)' cancelled at step \(stepIndex + 1)")
                try? await chainStateManager.markChainFailed(chainId: chainId)
                stateQueue.async(flags: .barrier) {
                    self.activeTasks.removeValue(forKey: chainCancelId)
                    self.taskStates[chainCancelId] = .cancelled
                }
                emitTaskEvent(taskId: chainCancelId, success: false, message: "Chain cancelled")
                return
            }

            // Parse tasks
            guard let stepTasks = stepData as? [[String: Any]] else {
                try? await chainStateManager.markChainFailed(chainId: chainId)
                stateQueue.async(flags: .barrier) {
                    self.activeTasks.removeValue(forKey: chainCancelId)
                    self.taskStates[chainCancelId] = .failed
                }
                emitTaskEvent(taskId: chainCancelId, success: false, message: "Invalid format")
                return
            }

            // Get previous results
            let previousStepData = try? await chainStateManager.getPreviousStepResult(
                chainId: chainId,
                currentStepIndex: stepIndex
            )
            var stepSucceeded = false
            // issue_57: namespaced "<taskId>.<key>" and merged across parallel tasks — see
            // mergeStepResult() for why (flat unprefixed keys never matched the documented
            // {{taskId.outputKey}} syntax, and parallel tasks used to overwrite each other).
            var stepResultData: [String: Any] = [:]

            // iOS 15 (Swift 5.5) compat: DartCallbackWorker tasks must run
            // sequentially because two concurrent withCheckedContinuation +
            // DispatchQueue.main.async invocations inside withTaskGroup can
            // prevent continuations from being resumed on the iOS 15 runtime.
            // Native workers don't use the main-thread bridge and are safe to
            // run in parallel via withTaskGroup.
            let hasDartCallbackWorker = stepTasks.contains {
                ($0["workerClassName"] as? String) == "DartCallbackWorker"
            }

            if hasDartCallbackWorker {
                // Serial path: run each task one after another, emitting per-task events.
                var allSucceeded = true
                for taskData in stepTasks {
                    guard let taskId = taskData["id"] as? String,
                          let workerClassName = taskData["workerClassName"] as? String,
                          let originalConfig = taskData["workerConfig"] as? [String: Any] else {
                        continue
                    }
                    let workerConfig = substitutePlaceholders(config: originalConfig, data: previousStepData ?? [:])
                    let taskResult = await executeWorkerSync(
                        taskId: taskId,
                        workerClassName: workerClassName,
                        workerConfig: workerConfig,
                        qos: qos
                    )
                    if !taskResult.success {
                        allSucceeded = false
                    } else if let data = taskResult.data {
                        mergeStepResult(&stepResultData, taskId: taskId, data: data)
                    }
                }
                stepSucceeded = allSucceeded
            } else {
                // Parallel path: native workers can run concurrently.
                await withTaskGroup(of: (String, WorkerResult).self) { group in
                    for taskData in stepTasks {
                        guard let taskId = taskData["id"] as? String,
                              let workerClassName = taskData["workerClassName"] as? String,
                              let originalConfig = taskData["workerConfig"] as? [String: Any] else {
                            continue
                        }
                        let workerConfig = substitutePlaceholders(config: originalConfig, data: previousStepData ?? [:])
                        group.addTask {
                            let result = await self.executeWorkerSync(
                                taskId: taskId,
                                workerClassName: workerClassName,
                                workerConfig: workerConfig,
                                qos: qos
                            )
                            return (taskId, result)
                        }
                    }
                    var allSucceeded = true
                    for await (taskId, taskResult) in group {
                        if !taskResult.success {
                            allSucceeded = false
                        } else if let data = taskResult.data {
                            mergeStepResult(&stepResultData, taskId: taskId, data: data)
                        }
                    }
                    stepSucceeded = allSucceeded
                }
            }

            if !stepSucceeded {
                try? await chainStateManager.markChainFailed(chainId: chainId)
                stateQueue.async(flags: .barrier) {
                    self.activeTasks.removeValue(forKey: chainCancelId)
                    self.taskStates[chainCancelId] = .failed
                }
                emitTaskEvent(taskId: chainCancelId, success: false, message: "Chain failed at step \(stepIndex + 1)")
                return
            }

            // Save progress
            try? await chainStateManager.saveStepResult(chainId: chainId, stepIndex: stepIndex, resultData: stepResultData.isEmpty ? nil : stepResultData)
            try? await chainStateManager.advanceToNextStep(chainId: chainId)
        }

        // Complete
        try? await chainStateManager.markChainCompleted(chainId: chainId)
        stateQueue.async(flags: .barrier) {
            self.activeTasks.removeValue(forKey: chainCancelId)
            self.taskStates[chainCancelId] = .completed
        }
        emitTaskEvent(taskId: chainCancelId, success: true, message: "Chain completed")
    }

    // MARK: - Security Helpers

    /// Merge a completed task's output data into a step's accumulated result set,
    /// namespacing keys as "<taskId>.<key>". issue_57: results used to be stored flat
    /// (unprefixed) which never matched the documented {{taskId.outputKey}} placeholder
    /// syntax, and a parallel step's tasks overwrote each other's data (only the
    /// last-to-finish task's data survived). Namespacing fixes both at once.
    private func mergeStepResult(_ accumulated: inout [String: Any], taskId: String, data: [String: Any]) {
        for (key, value) in data {
            accumulated["\(taskId).\(key)"] = value
        }
    }

    /// Replace placeholders like {{taskId.key}} with values from previous chain steps.
    private func substitutePlaceholders(config: [String: Any], data: [String: Any]) -> [String: Any] {
        var result = config

        for (key, value) in config {
            if let strValue = value as? String {
                result[key] = resolveConfigValue(strValue, with: data)
            } else if let dictValue = value as? [String: Any] {
                result[key] = substitutePlaceholders(config: dictValue, data: data)
            } else if let arrayValue = value as? [[String: Any]] {
                result[key] = arrayValue.map { substitutePlaceholders(config: $0, data: data) }
            }
        }

        return result
    }

    /// Resolve a single config string value against previous-step data.
    ///
    /// issue_57: a config value that is *entirely* one placeholder (e.g. `"{{probe.width}}"`,
    /// optionally padded with whitespace) returns the original typed value from `data` — Int,
    /// Double, Bool, etc. — instead of always stringifying it. That lets chain substitution
    /// target numeric/bool config fields (e.g. `cropRect.x`), not just String ones. A
    /// placeholder embedded in a larger string (e.g. `"/tmp/{{downloader.id}}.zip"`) still
    /// goes through the old string-interpolation path, since there's no single typed value
    /// to return for a partial match.
    private func resolveConfigValue(_ text: String, with data: [String: Any]) -> Any {
        if let wholeMatchRegex = try? NSRegularExpression(pattern: "^\\s*\\{\\{([^\\}]+)\\}\\}\\s*$"),
           let match = wholeMatchRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let keyRange = Range(match.range(at: 1), in: text) {
            let placeholderKey = String(text[keyRange]).trimmingCharacters(in: .whitespaces)
            // Unresolved key: leave the literal placeholder untouched rather than
            // failing the step — the same behavior as the partial-match string path below.
            return data[placeholderKey] ?? text
        }
        return performSubstitution(in: text, with: data)
    }

    private func performSubstitution(in text: String, with data: [String: Any]) -> String {
        var substituted = text
        let pattern = "\\{\\{([^\\}]+)\\}\\}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }

        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))

        for match in matches.reversed() {
            guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
            let placeholderKey = String(text[keyRange]).trimmingCharacters(in: .whitespaces)

            if let replacementValue = data[placeholderKey] {
                let stringReplacement = "\(replacementValue)"
                if let fullRange = Range(match.range, in: substituted) {
                    substituted.replaceSubrange(fullRange, with: stringReplacement)
                }
            }
        }

        return substituted
    }

    // MARK: - Worker Execution

    struct RetryConfig {
        let maxRetries: Int
        let initialDelayMs: Int64
        let policy: String

        static let noRetry = RetryConfig(maxRetries: 0, initialDelayMs: 30_000, policy: "exponential")

        static func from(constraintsMap: [String: Any]?) -> RetryConfig {
            // Flutter MethodChannel numbers arrive as NSNumber on iOS; read via NSNumber so an
            // integer isn't silently dropped to 0 (= no retry). Default 3 matches the Dart
            // Constraints.maxRetries default so absent-value paths still retry like Android.
            let maxRetries = (constraintsMap?["maxRetries"] as? NSNumber)?.intValue
                ?? (constraintsMap?["maxRetries"] as? Int)
                ?? 3
            let delayMs = (constraintsMap?["backoffDelayMs"] as? NSNumber)?.int64Value ?? 30_000
            let policy = constraintsMap?["backoffPolicy"] as? String ?? "exponential"
            return RetryConfig(maxRetries: maxRetries, initialDelayMs: delayMs, policy: policy)
        }
    }

    func executeWorkerSync(
        taskId: String,
        workerClassName: String,
        workerConfig: [String: Any],
        qos: String = "background",
        retryConfig: RetryConfig = .noRetry,
        preMintedExecutionId: String? = nil,
        deadline: Date? = nil
    ) async -> WorkerResult {
        let workerStartTime = Date()

        // Per-task deadline (1.12.0): a task that has not started by then is skipped and
        // reported as a failure without retry. Checked here, before the "started" event, and
        // again once an execution slot is free, since waiting for one can pass the deadline.
        // The message prefix must match TaskEvent.deadlineExceededMessage on the Dart side.
        func deadlineMissed() -> WorkerResult? {
            guard let deadline else { return nil }
            let lateMs = Int64(Date().timeIntervalSince(deadline) * 1000)
            guard lateMs > 0 else { return nil }
            return .failure(message: "Deadline exceeded by \(lateMs)ms — task skipped", shouldRetry: false)
        }
        if let missed = deadlineMissed() {
            NativeLogger.d("Task '\(taskId)': \(missed.message ?? "deadline exceeded")")
            emitTaskEvent(taskId: taskId, success: false, message: missed.message)
            return missed
        }

        emitTaskStarted(taskId: taskId, workerType: workerClassName)

        // Header and remote-config middleware. Applied when the task runs, so every path
        // that ends here gets it and added headers are not written into stored task configs.
        let effectiveConfig = NativeWorkmanagerPlugin.applyMiddleware(
            workerClassName: workerClassName, config: workerConfig)

        let totalAttempts = 1 + max(0, retryConfig.maxRetries)
        var delayMs = retryConfig.initialDelayMs
        var lastResult: WorkerResult = .failure(message: "No attempt made")

        for attempt in 1...totalAttempts {
            guard !Task.isCancelled else {
                return .failure(message: "Cancelled before attempt \(attempt)/\(totalAttempts)")
            }
            do {
                try await concurrencyLimiter.acquire()
            } catch {
                return .failure(message: "Cancelled while waiting for execution slot")
            }
            if let missed = deadlineMissed() {
                await concurrencyLimiter.release()
                lastResult = missed
                break
            }
            // preMintedExecutionId (see replaceActiveTask) names ONE specific
            // execution — the one that atomically replaced whatever was
            // previously registered for taskId at enqueue/resume time. It
            // only applies to attempt 1: a retry is a fresh execution that
            // nothing external raced against, so it mints its own id lazily
            // like any other caller of _executeWorker. Reusing the same
            // preminted id across retries would be actively wrong — attempt
            // 1's `defer { endExecution(...) }` already clears
            // currentExecutionId[taskId] when it finishes, so attempt 2
            // would run with an id that's no longer registered as "current"
            // and a cancel() landing during attempt 2 would resolve against
            // the wrong bucket.
            lastResult = await _executeWorker(
                taskId: taskId,
                workerClassName: workerClassName,
                workerConfig: effectiveConfig,
                qos: qos,
                shouldEmitEvent: false,
                preMintedExecutionId: attempt == 1 ? preMintedExecutionId : nil
            )
            await concurrencyLimiter.release()

            if lastResult.success { break }
            if !lastResult.shouldRetry {
                NativeLogger.d("[Retry] Task '\(taskId)': shouldRetry=false — not retrying after attempt \(attempt)/\(totalAttempts)")
                break
            }

            if attempt < totalAttempts {
                NativeLogger.d("[Retry] Task '\(taskId)': attempt \(attempt)/\(totalAttempts) failed — retrying in \(delayMs)ms")
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                guard !Task.isCancelled else {
                    return .failure(message: "Cancelled during retry backoff (attempt \(attempt)/\(totalAttempts))")
                }
                if retryConfig.policy == "exponential" {
                    delayMs = min(delayMs * 2, 3_600_000) // cap at 1 hour
                }
            }
        }

        let durationMs = Int64(Date().timeIntervalSince(workerStartTime) * 1000)

        if lastResult.success {
            NativeLogger.d("Task '\(taskId)' completed successfully")
            emitTaskEvent(taskId: taskId, success: true, message: lastResult.message, resultData: lastResult.data)
        } else {
            NativeLogger.d("Task '\(taskId)' failed after \(totalAttempts) attempt(s)")
            emitTaskEvent(taskId: taskId, success: false, message: lastResult.message ?? "Worker failed", resultData: lastResult.data)
        }

        // Fire LoggingMiddleware POST (fire-and-forget, never blocks worker result).
        NativeWorkmanagerPlugin.applyLoggingMiddleware(
            taskId: taskId,
            workerClassName: workerClassName,
            success: lastResult.success,
            message: lastResult.message,
            durationMs: durationMs
        )

        return lastResult
    }

    func _executeWorker(
        taskId: String,
        workerClassName: String,
        workerConfig: [String: Any],
        qos: String = "background",
        shouldEmitEvent: Bool = false,
        preMintedExecutionId: String? = nil
    ) async -> WorkerResult {
        NativeLogger.d("Executing task '\(taskId)' in chain with QoS: \(qos)...")

        // DartCallbackWorker is async-native — await directly, no withCheckedContinuation needed.
        // Using an unstructured Task {} inside withCheckedContinuation caused scheduling issues
        // on iOS 15 when two DartCallbackWorker tasks ran in parallel inside withTaskGroup.
        if workerClassName == "DartCallbackWorker" {
            return await executeDartWorkerViaMethodChannel(
                workerConfig: workerConfig,
                taskId: taskId,
                preMintedExecutionId: preMintedExecutionId
            )
        }

        let qosClass = mapQoS(qos)

        // Bridge outer Task cancellation into the WorkerEnvironment.isCancelled closure.
        // The inner Task is unstructured so it doesn't inherit cancellation automatically;
        // withTaskCancellationHandler propagates the outer cancellation via a shared flag.
        final class CancellationFlag: @unchecked Sendable { var cancelled = false }
        let cancelFlag = CancellationFlag()

        return await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { (continuation: CheckedContinuation<WorkerResult, Never>) in
                    Task(priority: mapToConcurrencyPriority(qos)) {
                        var enrichedConfig = workerConfig
                        enrichedConfig["__taskId"] = taskId

                        let inputJson: String
                        if let nestedInput = workerConfig["input"] as? String {
                            inputJson = nestedInput
                        } else {
                            guard let jsonData = try? JSONSerialization.data(withJSONObject: enrichedConfig),
                                  let configJson = String(data: jsonData, encoding: .utf8) else {
                                NativeLogger.d("Error serializing worker config")
                                continuation.resume(returning: .failure(message: "Config serialization failed"))
                                return
                            }
                            inputJson = configJson
                        }

                        guard let worker = IosWorkerFactory.createWorker(className: workerClassName, limitConcurrency: false) else {
                            NativeLogger.d("Unknown worker class: \(workerClassName)")
                            continuation.resume(returning: .failure(message: "Unknown worker class"))
                            return
                        }

                        self.stateQueue.sync(flags: .barrier) {
                            self.workers[taskId] = worker
                        }

                        defer {
                            self.stateQueue.sync(flags: .barrier) {
                                self.workers.removeValue(forKey: taskId)
                            }
                        }

                        do {
                            let env = WorkerEnvironment(
                                progressListener: nil,
                                isCancelled: { KotlinBoolean(bool: cancelFlag.cancelled) }
                            )
                            let result = try await worker.doWork(input: inputJson, env: env)
                            continuation.resume(returning: result)
                        } catch {
                            NativeLogger.d("Task '\(taskId)' error: \(error.localizedDescription)")
                            continuation.resume(returning: .failure(message: error.localizedDescription))
                        }
                    }
                }
            },
            onCancel: { cancelFlag.cancelled = true }
        )
    }

    private func mapToConcurrencyPriority(_ qos: String) -> _Concurrency.TaskPriority {
        switch qos.lowercased() {
        case "userinteractive": return .high
        case "userinitiated":   return .userInitiated
        case "utility":         return .utility
        case "background":      return .background
        default:                return .background
        }
    }

    func executeDartWorkerViaMethodChannel(
        workerConfig: [String: Any],
        taskId: String,
        preMintedExecutionId: String? = nil
    ) async -> WorkerResult {
        // Issue #72: mint a fresh executionId for THIS invocation, distinct
        // from taskId, mirroring Android's DartCallbackWorker (which mints
        // one per doWork() call). handleEnqueue's existingPolicy: .replace
        // can cancel an outgoing execution and start a new one under the SAME
        // taskId — a bare taskId-keyed cancellation mark cannot tell the two
        // apart, so this is what lets isTaskCancelled() resolve against the
        // specific execution polling it rather than whichever one happens to
        // share its taskId.
        //
        // 2026-09-24 improvement pass: minting AND registering it here was
        // NOT the narrow, sub-microsecond race it was originally scoped as —
        // a cancel() landing after handleEnqueue accepts a task but before
        // this line finally runs (e.g. while the task is parked inside
        // ConcurrencyLimiter.acquire(), waiting for one of the default 4
        // concurrent slots) fell back to marking the bare taskId, an
        // orphaned entry under the wrong key once this line's fresh
        // executionId registers — reproduces with only 5 DartWorkers ever in
        // flight, confirmed red-then-green by `lib_audit_5` in
        // device_integration_test.dart. replaceActiveTask now closes that gap
        // for its two callers (handleEnqueue, handleResume) by minting the id
        // and calling beginExecution SYNCHRONOUSLY, in the same atomic block
        // that cancels the outgoing execution — preMintedExecutionId is that
        // id, arriving already registered. Every other caller of this
        // function (chains, TaskGraph, BGTaskScheduler's periodic path, the
        // offline queue, and retry attempts 2+ of executeWorkerSync's own
        // loop) still doesn't have one to give, so this mints+registers its
        // own exactly as before — those paths still have the same gap,
        // tracked as a follow-up on PR #83.
        let executionId = preMintedExecutionId ?? UUID().uuidString
        if preMintedExecutionId == nil {
            DartTaskCancellationRegistry.shared.beginExecution(executionId, taskId: taskId)
        }
        // Issue #66/#72: whichever branch below runs, always drop this
        // execution's cancellation-registry entry once it's done — otherwise
        // a cancelled execution (or, worse, a reused taskId on a later run)
        // leaks or misreports "cancelled" forever. Scoped to executionId, not
        // taskId, so a slow-finishing outgoing execution's cleanup can never
        // wipe a replacing execution's tracking or stop notifier out from
        // under it (endExecution only clears taskId-level state if it still
        // points at this executionId) — see DartTaskCancellationRegistry.
        defer { DartTaskCancellationRegistry.shared.endExecution(executionId, taskId: taskId) }

        guard let callbackId = workerConfig["callbackId"] as? String else {
            return WorkerResult.failure(message: "DartCallbackWorker: missing callbackId in config")
        }
        // Inject __taskId (progress reporting) and __executionId (issue #72
        // cancellation precision) into the input JSON. The Dart side only
        // receives the inner "input" string — mirrors Android's
        // DartCallbackWorker, which merges both into that inner object before
        // forwarding to Dart.
        let input = Self.mergeTaskId(into: workerConfig["input"] as? String, taskId: taskId, executionId: executionId)

        // Honor user-configured DartWorker.timeoutMs across both execution paths
        // (foreground main-channel and killed-app FlutterEngineManager fallback).
        // Issue #30: timeoutMs was previously ignored, so callbacks were always cut at 25 s.
        let timeoutMsValue = (workerConfig["timeoutMs"] as? NSNumber)?.int64Value
                          ?? (workerConfig["timeoutMs"] as? Int64)

        // Issue #75: stop-notification hook. All three are owned by the Dart API
        // (DartWorker.onStoppedId / cancelGrace) and only forwarded here.
        //
        // `cancelGraceMs` absent is NOT the same as 0: absent means notify-only
        // (never tear the engine down — the pre-#75 behaviour), 0 means tear down
        // as soon as the handler returns. So test for the key's presence rather
        // than coalescing a missing value to 0.
        let onStoppedHandleValue = workerConfig["onStoppedHandle"]
        let onStoppedHandle = (onStoppedHandleValue as? NSNumber)?.int64Value
                           ?? (onStoppedHandleValue as? Int64)
        let onStoppedId = workerConfig["onStoppedId"] as? String
        let hasCancelGrace = workerConfig["cancelGraceMs"] != nil
            && !(workerConfig["cancelGraceMs"] is NSNull)
        let cancelGraceMsValue: Int64? = hasCancelGrace
            ? ((workerConfig["cancelGraceMs"] as? NSNumber)?.int64Value
                ?? (workerConfig["cancelGraceMs"] as? Int64))
            : nil

        guard let channel = methodChannel else {
            let handleValue = workerConfig["callbackHandle"]
            guard let callbackHandle = (handleValue as? NSNumber)?.int64Value
                                    ?? (handleValue as? Int64) else {
                return WorkerResult.failure(message: "DartCallbackWorker: missing callbackHandle for background execution")
            }
            NativeLogger.d("DartCallbackWorker: No main channel — using FlutterEngineManager for '\(callbackId)'")
            // Issue #75: killed-app / headless path. The stop handler must be
            // addressed by HANDLE here — this engine never ran initialize(), so
            // it has no onStoppedHandlers registry to resolve an id against.
            if let onStoppedHandle = onStoppedHandle {
                DartTaskCancellationRegistry.shared.registerStopNotifier(
                    taskId, cancelGraceMs: cancelGraceMsValue
                ) { graceMs in
                    FlutterEngineManager.shared.notifyDartTaskStopped(
                        onStoppedHandle: onStoppedHandle,
                        onStoppedId: onStoppedId,
                        input: input,
                        taskId: taskId,
                        cancelGraceMs: graceMs
                    )
                }
            }
            do {
                let success: Bool
                if let timeoutMs = timeoutMsValue {
                    let timeoutSeconds = TimeInterval(timeoutMs) / 1000.0
                    success = try await FlutterEngineManager.shared.executeDartCallback(
                        callbackHandle: callbackHandle, input: input, timeoutSeconds: timeoutSeconds)
                } else {
                    success = try await FlutterEngineManager.shared.executeDartCallback(
                        callbackHandle: callbackHandle, input: input)
                }
                return success ? .success(message: "Callback returned true")
                               : .failure(message: "Callback returned false", shouldRetry: true)
            } catch {
                return WorkerResult.failure(message: "DartCallbackWorker: \(error.localizedDescription)")
            }
        }

        NativeLogger.d("DartCallbackWorker: Executing '\(callbackId)' via main method channel")
        // Issue #75: foreground / simulator path — the real execution path on
        // iOS outside a killed-app background launch. The main isolate DID run
        // initialize(), so it resolves the handler by ID out of
        // `onStoppedHandlers`; only the headless path needs the raw handle.
        // Registering only when an id is present keeps a task that opted out
        // from paying for a channel round-trip on every cancel.
        if let onStoppedId = onStoppedId {
            DartTaskCancellationRegistry.shared.registerStopNotifier(
                taskId, cancelGraceMs: cancelGraceMsValue
            ) { [weak self] graceMs in
                guard let channel = self?.methodChannel else { return }
                DispatchQueue.main.async {
                    channel.invokeMethod("onDartTaskStopped", arguments: [
                        "onStoppedId": onStoppedId,
                        "input": input,
                        "taskId": taskId,
                        "cancelGraceMs": graceMs as Any?
                    ] as [String: Any?])
                }
            }
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                var args: [String: Any?] = [
                    "callbackId": callbackId,
                    "input": input
                ]
                if let timeoutMs = timeoutMsValue {
                    args["timeoutMs"] = timeoutMs
                }
                channel.invokeMethod("executeDartCallback", arguments: args) { result in
                    if let success = result as? Bool {
                        continuation.resume(returning: success
                            ? .success(message: "Callback returned true")
                            : .failure(message: "Callback returned false", shouldRetry: true))
                    } else if let flutterError = result as? FlutterError {
                        continuation.resume(returning: .failure(
                            message: "Callback error: \(flutterError.message ?? "unknown")"))
                    } else {
                        continuation.resume(returning: .failure(
                            message: "No callback executor — call NativeWorkManager.initialize(dartWorkers:)"))
                    }
                }
            }
        }
    }

    /// Merge `__taskId` (progress reporting) and, when given, `__executionId`
    /// (issue #72 cancellation precision) into a DartWorker input JSON
    /// string. Returns a JSON object string. Mirrors Android's
    /// DartCallbackWorker input enrichment; falls back to the original string
    /// if the input is a non-object JSON that cannot carry the keys.
    static func mergeTaskId(into inputJson: String?, taskId: String, executionId: String? = nil) -> String? {
        var obj: [String: Any] = [:]
        if let json = inputJson, !json.isEmpty, json != "null" {
            if let data = json.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                obj = parsed
            } else {
                // Non-object JSON (scalar/array) — cannot inject; keep as-is.
                return inputJson
            }
        }
        obj["__taskId"] = taskId
        if let executionId {
            obj["__executionId"] = executionId
        }
        guard let merged = try? JSONSerialization.data(withJSONObject: obj),
              let mergedString = String(data: merged, encoding: .utf8) else {
            return inputJson
        }
        return mergedString
    }

    private func mapQoS(_ qos: String) -> DispatchQoS.QoSClass {
        switch qos.lowercased() {
        case "userinteractive":
            return .userInteractive
        case "userinitiated":
            return .userInitiated
        case "utility":
            return .utility
        case "background":
            return .background
        default:
            return .background
        }
    }
}
