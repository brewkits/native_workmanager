import Foundation
import KMPWorkManager
import CommonCrypto

/// Swift bridge to KMP WorkManager framework
/// Phase 2: Direct NativeTaskScheduler initialization (simplified approach)
public class KMPBridge {

    public static let shared = KMPBridge()

    private var isInitialized = false
    private var scheduler: BackgroundTaskScheduler?

    private init() {}

    /// Initialize KMP WorkManager with direct NativeTaskScheduler.
    public func initialize(diskSpaceBufferMB: Int = 20) {
        guard !isInitialized else {
            NativeLogger.d("KMPBridge: Already initialized")
            return
        }

        let bufferBytes = Int64(diskSpaceBufferMB) * 1024 * 1024
        let storageConfig = IosFileStorageConfig(
            diskSpaceBufferBytes: bufferBytes,
            deletedMarkerMaxAgeMs: 7 * 24 * 60 * 60 * 1000,
            isTestMode: nil,
            fileCoordinationTimeoutMs: 30000
        )
        let fileStorage = IosFileStorage(config: storageConfig, baseDirectory: nil)
        
        scheduler = NativeTaskScheduler(
            additionalPermittedTaskIds: [],
            diskSpaceBufferBytes: bufferBytes,
            singleTaskExecutor: nil,
            chainExecutor: nil,
            fileStorage: fileStorage,
            scope: nil,
            forceWaitMigration: false
        )

        isInitialized = true
        NativeLogger.d("KMPBridge: Initialized with NativeTaskScheduler from kmpworkmanager v3.4.1")
    }

    public func reinitialize(diskSpaceBufferMB: Int) {
        let bufferBytes = Int64(diskSpaceBufferMB) * 1024 * 1024
        let storageConfig = IosFileStorageConfig(
            diskSpaceBufferBytes: bufferBytes,
            deletedMarkerMaxAgeMs: 7 * 24 * 60 * 60 * 1000,
            isTestMode: nil,
            fileCoordinationTimeoutMs: 30000
        )
        let fileStorage = IosFileStorage(config: storageConfig, baseDirectory: nil)
        
        scheduler = NativeTaskScheduler(
            additionalPermittedTaskIds: [],
            diskSpaceBufferBytes: bufferBytes,
            singleTaskExecutor: nil,
            chainExecutor: nil,
            fileStorage: fileStorage,
            scope: nil,
            forceWaitMigration: false
        )
        NativeLogger.d("KMPBridge: scheduler recreated with diskSpaceBuffer=\(diskSpaceBufferMB)MB")
    }

    public func isReady() -> Bool {
        return isInitialized && scheduler != nil
    }

    /// Returns the underlying scheduler.
    ///
    /// - Important: Returns `nil` if `initialize()` has not been called first.
    ///   Callers **must** check for nil; a silent nil return means no task will
    ///   be scheduled and there will be no error — tasks are silently dropped.
    public func getScheduler() -> BackgroundTaskScheduler? {
        if !isInitialized || scheduler == nil {
            NativeLogger.e(
                "KMPBridge: getScheduler() called before initialize(). " +
                "Call KMPBridge.shared.initialize() during plugin setup."
            )
        }
        return scheduler
    }

    public func getTaskEventBus() -> TaskEventBus {
        return TaskEventBus.shared
    }
}

// MARK: - Auth Refresh Models

public struct TokenRefreshConfig: Codable {
    public let url: String
    public let headers: [String: String]?
    public let method: String?
    public let body: [String: AnyCodable]?
    public let responseKey: String?
    public let tokenHeaderName: String?
    public let tokenPrefix: String?

    public static func from(_ dict: [String: Any]?) -> TokenRefreshConfig? {
        guard let dict = dict,
              let url = dict["url"] as? String else {
            return nil
        }

        var decodedBody: [String: AnyCodable]? = nil
        if let bodyDict = dict["body"] as? [String: Any] {
            decodedBody = bodyDict.mapValues { AnyCodable($0) }
        }

        return TokenRefreshConfig(
            url: url,
            headers: dict["headers"] as? [String: String],
            method: dict["method"] as? String,
            body: decodedBody,
            responseKey: dict["responseKey"] as? String,
            tokenHeaderName: dict["tokenHeaderName"] as? String,
            tokenPrefix: dict["tokenPrefix"] as? String
        )
    }

    public var effectiveMethod: String { method ?? "POST" }
    public var effectiveResponseKey: String { responseKey ?? "access_token" }
    public var effectiveTokenHeaderName: String { tokenHeaderName ?? "Authorization" }
    public var effectiveTokenPrefix: String { tokenPrefix ?? "" }
}

@available(iOS 13.0, *)
public actor AuthTokenManager {
    public static let shared = AuthTokenManager()
    private init() {}
    private var ongoingRefreshTask: Task<String?, Never>?
    private var cachedNewToken: String?

    /// Refreshes the auth token, deduplicating concurrent refresh requests.
    public func refreshToken(config: TokenRefreshConfig, currentSession: URLSession) async -> String? {
        if let token = cachedNewToken { return token }
        if let task = ongoingRefreshTask { return await task.value }

        let refreshTask = Task<String?, Never> {
            do {
                guard let url = SecurityValidator.validateURL(config.url) else { return nil }
                var request = URLRequest(url: url)
                request.httpMethod = config.effectiveMethod
                config.headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }

                if let body = config.body {
                    let jsonData = try JSONEncoder().encode(body)
                    request.httpBody = jsonData
                    if request.value(forHTTPHeaderField: "Content-Type") == nil {
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    }
                }

                let (data, response) = try await currentSession.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse,
                      (200..<300).contains(httpResponse.statusCode),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return nil
                }
                
                // Support nested keys (e.g. "auth.token")
                let keyParts = config.effectiveResponseKey.split(separator: ".")
                var current: Any? = json
                for part in keyParts {
                    if let dict = current as? [String: Any] {
                        current = dict[String(part)]
                    } else {
                        current = nil
                        break
                    }
                }
                
                return current as? String
            } catch {
                return nil
            }
        }

        ongoingRefreshTask = refreshTask
        let result = await refreshTask.value
        ongoingRefreshTask = nil
        if let token = result { cachedNewToken = token }
        return result
    }

    public func invalidateCachedToken() {
        cachedNewToken = nil
    }
}

// MARK: - Security Helpers

public struct CertificatePinningConfig {
    public let pins: [String: [String]]

    public static func from(_ dict: [String: Any]?) -> CertificatePinningConfig? {
        guard let dict = dict,
              let pins = dict["pins"] as? [String: [String]], !pins.isEmpty else {
            return nil
        }
        return CertificatePinningConfig(pins: pins)
    }
}

public func makeURLSession(pinningConfig: CertificatePinningConfig?, timeoutInterval: TimeInterval) -> URLSession {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = timeoutInterval
    configuration.timeoutIntervalForResource = timeoutInterval

    if let config = pinningConfig {
        // URLCache.shared is process-wide and independent of which URLSession serves a
        // request — a response cached from an earlier, correctly-pinned request to this
        // same URL would otherwise be replayed here without a new TLS handshake, so a
        // later request configured with a DIFFERENT (or wrong) pin could silently receive
        // that stale cached response instead of ever being checked against its own pin.
        // Confirmed empirically: device_integration_test.dart's "wrong pin rejects the
        // connection" case passed in isolation but failed when run right after the
        // "correct pin" case against the same URL, until this was added. A pinned
        // session's whole purpose is to verify the live connection every time.
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        let delegate = PinningDelegate(config: config)
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    } else {
        return URLSession(configuration: configuration)
    }
}

/// ASN.1 SubjectPublicKeyInfo headers, by key type, and the `sha256/…` pin built from them.
///
/// `SecKeyCopyExternalRepresentation` hands back the **raw key**, while a `sha256/…` pin — the
/// form OkHttp, TrustKit, openssl and every pin-generating tool emit, and the same form this
/// plugin's Android `HttpSecurityHelper.applyCertificatePinning` expects — is the hash of the
/// full SubjectPublicKeyInfo, which prefixes the key with an AlgorithmIdentifier.
///
/// Each header is the exact prefix `openssl pkey -pubout -outform DER` emits for that key type,
/// and `TlsPinningTests` checks every one against an openssl-computed pin. Do not edit one by
/// hand: up to 1.11.1 this file carried kmpworkmanager 3.5.0's wrong RSA-2048 header
/// (`30 53 … 03 42 00`), so a correctly pinned RSA-2048 host refused every connection, and
/// there was no RSA-3072 header at all. kmpworkmanager fixed the same bytes in 3.5.1.
///
/// A header embeds the encoded key's length, so it is valid for one exact raw size only:
/// 270 / 398 / 526 bytes for RSA with the public exponent 65537, 65 / 97 bytes for an
/// uncompressed EC P-256 / P-384 point. Anything else has no pin (`nil`) and is rejected,
/// never waved through: a pinning check that silently accepts a key type it cannot verify is
/// worse than no pinning, because the caller believes they are protected.
enum TlsPin {
    private static let rsa2048Header = hex("30820122300d06092a864886f70d01010105000382010f00")
    private static let rsa3072Header = hex("308201a2300d06092a864886f70d01010105000382018f00")
    private static let rsa4096Header = hex("30820222300d06092a864886f70d01010105000382020f00")
    private static let ecP256Header = hex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
    private static let ecP384Header = hex("3076301006072a8648ce3d020106052b81040022036200")

    /// First byte of an uncompressed EC point; an RSA key is a DER SEQUENCE (0x30) instead.
    private static let ecUncompressedPoint: UInt8 = 0x04

    static func spkiHeader(forRawKey rawKey: Data) -> Data? {
        if rawKey.first == ecUncompressedPoint {
            switch rawKey.count {
            case 65: return ecP256Header
            case 97: return ecP384Header
            default: return nil
            }
        }
        switch rawKey.count {
        case 270: return rsa2048Header
        case 398: return rsa3072Header
        case 526: return rsa4096Header
        default: return nil
        }
    }

    /// The `sha256/BASE64` pin for a raw public key, or `nil` for an unsupported key shape.
    static func spkiPin(forRawKey rawKey: Data) -> String? {
        guard let header = spkiHeader(forRawKey: rawKey) else { return nil }
        var spki = header
        spki.append(rawKey)
        return "sha256/" + sha256(spki).base64EncodedString()
    }

    /// Pin of each certificate in the chain the system built from the leaf, leaf first;
    /// `nil` where a certificate's key is unsupported.
    ///
    /// Every certificate counts, not only the leaf, so pinning an intermediate CA works as a
    /// backup pin — the rule OkHttp's `CertificatePinner` applies on Android. The chain is the
    /// path the system *built*, not the list the server sent, so a server cannot pass by
    /// attaching the pinned intermediate next to a leaf that intermediate never signed.
    static func chainPins(_ trust: SecTrust) -> [String?] {
        var certificates: [SecCertificate] = []
        if #available(iOS 15.0, *) {
            certificates = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        } else {
            let count = SecTrustGetCertificateCount(trust)
            for index in 0..<count {
                if let certificate = SecTrustGetCertificateAtIndex(trust, index) {
                    certificates.append(certificate)
                }
            }
        }
        return certificates.map { certificate in
            guard let key = SecCertificateCopyKey(certificate),
                  let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
                return nil
            }
            return spkiPin(forRawKey: raw)
        }
    }

    /// Constant-time string comparison, so pin matching leaks no timing signal.
    static func timingSafeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(aBytes, bBytes) { diff |= x ^ y }
        return diff == 0
    }

    private static func sha256(_ data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }

    private static func hex(_ string: String) -> Data {
        var data = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }
}

public class PinningDelegate: NSObject, URLSessionDelegate {
    private let config: CertificatePinningConfig

    public init(config: CertificatePinningConfig) {
        self.config = config
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {

        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host
        var allowedHashes: [String]?
        for (pattern, hashes) in config.pins {
            // Proper wildcard matching: "*.example.com" must not match "notexample.com".
            let matched: Bool
            if pattern.hasPrefix("*.") {
                let domain = String(pattern.dropFirst(2))  // "example.com"
                matched = host == domain || host.hasSuffix(".\(domain)")
            } else {
                matched = host == pattern
            }
            if matched {
                allowedHashes = hashes
                break
            }
        }

        guard let pins = allowedHashes else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Deliberately NOT doing our own SecTrustEvaluateWithError + useCredential here.
        // That was this delegate's previous shape, and it is the wrong one twice over: it
        // replaces the system's chain validation with hand-written code — a bug there turns
        // a pin into a way to accept an expired or untrusted certificate as long as the key
        // matches — and a peer implementation of this exact feature (kmpworkmanager's own
        // TlsPinning.ios.kt) independently hit real handshake failures from that pattern on
        // its own test devices. Instead: only check whether a public key in the chain the system
        // built (leaf or intermediate, see TlsPin.chainPins) matches a configured pin, and tell the system to run its OWN validation (performDefaultHandling)
        // either way. The pin becomes a strictly additional gate in front of normal validation,
        // and a bug in the key-matching code below cannot weaken it.
        switch matchesPin(serverTrust: serverTrust, pins: pins, host: host) {
        case .match:
            completionHandler(.performDefaultHandling, nil)
        case .mismatch, .unsupportedKey:
            // Loud on purpose. A pinning rejection looks like a network outage from the app's
            // side; without this the only symptom is requests to this host that never succeed.
            NativeLogger.e("[NativeWorkManager] TLS pinning rejected the connection to '\(host)' — " +
                "server key did not match any configured pin, or its key type is unsupported.")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    private enum PinMatch { case match, mismatch, unsupportedKey }

    private func matchesPin(serverTrust: SecTrust, pins: [String], host: String) -> PinMatch {
        let chainPins = TlsPin.chainPins(serverTrust)
        let matched = chainPins.contains { computed in
            guard let computed else { return false }
            return pins.contains { TlsPin.timingSafeEqual($0, computed) }
        }
        if matched { return .match }

        // No match, and the leaf itself could not be hashed: say so, the fix is different.
        if chainPins.first.flatMap({ $0 }) == nil { return .unsupportedKey }

        // The computed pins are logged on mismatch and nowhere else. They are not secret (each
        // is the hash of a public key the server just presented), and without them the only
        // way to see why a pinned host stopped connecting is to redo the handshake with openssl.
        NativeLogger.e("[NativeWorkManager] TLS pin mismatch for '\(host)': chain (leaf first) is " +
            chainPins.map { $0 ?? "<unsupported key>" }.joined(separator: ", ") +
            ". If the server key rotated, the first value is the one to add.")
        return .mismatch
    }
}
