import Foundation
import KMPWorkManager
import Flutter
import CryptoKit

extension NativeWorkmanagerPlugin {

    internal func handleRegisterRemoteTrigger(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let source = args["source"] as? String,
              let ruleMap = args["rule"] as? [String: Any],
              let payloadKey = ruleMap["payloadKey"] as? String,
              let workerMappings = ruleMap["workerMappings"] as? [String: Any] else {
            result(FlutterError(code: "INVALID_ARGS", message: "Missing required arguments", details: nil))
            return
        }

        guard let mappingsData = try? JSONSerialization.data(withJSONObject: workerMappings),
              let mappingsJson = String(data: mappingsData, encoding: .utf8) else {
            result(FlutterError(code: "SERIALIZATION_ERROR", message: "Failed to serialize worker mappings", details: nil))
            return
        }

        let secretKey = ruleMap["secretKey"] as? String

        if #available(iOS 13.0, *) {
            RemoteTriggerStore.shared.upsert(
                source: source,
                payloadKey: payloadKey,
                workerMappingsJson: mappingsJson,
                secretKey: secretKey
            )
            RemoteTriggerStore.shared.setRejectUnsignedCommands(
                source: source, reject: (ruleMap["rejectUnsignedCommands"] as? Bool) == true)
        }

        NativeLogger.d("✅ Remote trigger registered for \(source) (key: \(payloadKey), hmac: \(secretKey != nil))")
        result(nil)
    }

    /// Handle a remote notification and optionally trigger a native worker.
    @objc public static func onRemoteNotification(userInfo: [AnyHashable: Any],
                                                 completionHandler: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
        guard #available(iOS 13.0, *) else {
            completionHandler(.noData)
            return false
        }

        let payload = userInfo as? [String: Any] ?? [:]

        // A rule may be registered for `fcm`, `apns` or both. On iOS both arrive here.
        let records = ["fcm", "apns"].compactMap { RemoteTriggerStore.shared.getRule(source: $0) }

        if records.isEmpty {
            if let command = payload["native_wm"] {
                NativeLogger.w("⚠️ Executing UNAUTHENTICATED native_wm command (no remote-trigger rule/secretKey registered).")
                runDirectCommand(command, completionHandler: completionHandler)
                return true
            }
            completionHandler(.noData)
            return false
        }

        // The mapping each rule has for this payload, if any.
        let matches: [(value: String, workerClassName: String, workerConfig: [String: Any])?] = records.map { record in
            var triggerValue: String?
            if let val = payload[record.payloadKey] {
                triggerValue = "\(val)"
            } else if let data = payload["data"] as? [String: Any], let val = data[record.payloadKey] {
                triggerValue = "\(val)"
            }
            guard let val = triggerValue,
                  let mappingsData = record.workerMappingsJson.data(using: .utf8),
                  let mappings = try? JSONSerialization.jsonObject(with: mappingsData) as? [String: Any],
                  let mapping = mappings[val] as? [String: Any],
                  let workerClassName = mapping["workerClassName"] as? String,
                  let workerConfig = mapping["workerConfig"] as? [String: Any] else { return nil }
            return (val, workerClassName, workerConfig)
        }

        let candidates = zip(records, matches).map { record, match in
            RemoteTriggerSignature.RuleCandidate(
                secretKey: record.secretKey,
                rejectUnsignedCommands: RemoteTriggerStore.shared.rejectsUnsignedCommands(source: record.source),
                matchesPayload: match != nil)
        }
        let command = payload["native_wm"]
        let decision = RemoteTriggerSignature.decide(rules: candidates, hasCommand: command != nil) { secret in
            RemoteTriggerSignature.verify(
                payload: payload, secretKey: secret, now: Date(),
                nonces: RemoteTriggerSignature.sharedNonces
            ) { legacySignature in
                verifyHmac(payload: payload, secretKey: secret, signature: legacySignature)
            }
        }

        let legacyWarning = "⚠️ Remote trigger used the DEPRECATED v1 signature (no timestamp/nonce, replayable). Switch your backend to v2."
        let index: Int
        switch decision {
        case .ignore:
            completionHandler(.noData)
            return false
        case .reject(let reason):
            NativeLogger.w("⚠️ Remote trigger REJECTED (\(reason))")
            completionHandler(.failed)
            return false
        case .runCommand(let signed, let legacy):
            if legacy { NativeLogger.w(legacyWarning) }
            if !signed {
                NativeLogger.w("⚠️ Unsigned remote command: no secretKey is set on the rule, so anyone who can deliver a push can run native_wm commands. Set RemoteTriggerRule.secretKey.")
            }
            runDirectCommand(command as Any, completionHandler: completionHandler)
            return true
        case .runMapping(let matched, let legacy):
            if legacy { NativeLogger.w(legacyWarning) }
            index = matched
        }

        guard let match = matches[index] else {
            completionHandler(.noData)
            return false
        }
        let val = match.value
        let workerClassName = match.workerClassName
        let workerConfig = match.workerConfig
        NativeLogger.d("📡 Processing remote trigger: \(records[index].source) (mapped via \(records[index].payloadKey))")

        let substitutedConfig = CommandProcessor.substituteTemplates(in: workerConfig, with: payload)
        let taskId = "remote_\(val)_\(UUID().uuidString.prefix(8))"

        NativeLogger.d("✅ Remote trigger matched '\(val)': Executing \(workerClassName) (\(taskId))")

        Task {
            let success = await CommandProcessor.executeWorkerStateless(
                taskId: taskId,
                workerClassName: workerClassName,
                workerConfig: substitutedConfig
            )
            completionHandler(success ? .newData : .failed)
        }

        return true
    }

    private static func runDirectCommand(_ command: Any,
                                         completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard #available(iOS 13.0, *) else { return }
        NativeLogger.d("📡 Processing direct command (Native WM)")
        Task {
            let cmdMap = (command as? [String: Any]) ?? (try? JSONSerialization.jsonObject(with: (command as? String ?? "").data(using: .utf8) ?? Data()) as? [String: Any]) ?? [:]
            let success = await CommandProcessor.handleDirectRemoteCommand(command: cmdMap)
            completionHandler(success ? .newData : .failed)
        }
    }

    private static func verifyHmac(payload: [String: Any], secretKey: String, signature: String) -> Bool {
        if #available(iOS 13.0, *) {
            let filteredKeys = payload.keys.filter { $0 != "x-native-wm-signature" }.sorted()
            let dataToSign = filteredKeys.map { key in
                let value = payload[key]
                let valueStr: String
                
                if let dict = value as? [String: Any] {
                    let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .fragmentsAllowed])
                    valueStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "\(value ?? "null")"
                } else if let array = value as? [Any] {
                    let data = try? JSONSerialization.data(withJSONObject: array, options: [.sortedKeys, .fragmentsAllowed])
                    valueStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "\(value ?? "null")"
                } else {
                    valueStr = "\(value ?? "null")"
                }
                return "\(key)=\(valueStr)"
            }.joined(separator: "|")
            
            guard let keyData = secretKey.data(using: .utf8),
                  let messageData = dataToSign.data(using: .utf8) else {
                return false
            }
            
            let key = SymmetricKey(data: keyData)

            // Constant-time verification. Swift's String `==` short-circuits on the
            // first mismatch, which can leak how many leading bytes matched (timing
            // side-channel). CryptoKit's isValidAuthenticationCode compares in
            // constant time. Decode the provided hex first so we compare raw bytes.
            guard let providedMac = Self.dataFromHexString(signature) else { return false }
            return HMAC<SHA256>.isValidAuthenticationCode(
                providedMac, authenticating: messageData, using: key)
        }
        return false
    }

    /// Decode a hex string to Data, or nil if it is malformed (odd length / non-hex).
    private static func dataFromHexString(_ hex: String) -> Data? {
        guard !hex.isEmpty, hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}
