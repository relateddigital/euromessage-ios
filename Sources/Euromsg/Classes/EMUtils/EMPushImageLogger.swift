//
//  EMPushImageLogger.swift
//  Euromsg
//

import Foundation
import Network
import UserNotifications

/// Reports push images that could not be shown on the device.
///
/// Every failure is persisted before it is sent and removed only after Graylog accepts it,
/// so failures caused by a dead network or an extension terminated right after
/// `contentHandler` are delivered on a later run instead of being lost.
///
/// Messages are single-line `key=value` pairs so they can be split with a Graylog extractor:
/// `[PUSH_IMAGE] category=NETWORK pushId=... reason="..." url=... error=NSURLErrorDomain/-1001 ...`
enum EMPushImageLogger {

    enum Category: String {
        /// The image or its URL is the problem (invalid URL, 4xx, unsupported or corrupt file).
        case content = "CONTENT"
        /// The image host answered with an error (5xx, bad response, certificate).
        case server = "SERVER"
        /// The device could not reach the image host (offline, timeout, DNS, Low Data Mode).
        case network = "NETWORK"
        /// The image was downloaded but the SDK or the OS could not attach it.
        case sdkDevice = "SDK_DEVICE"
        case unknown = "UNKNOWN"
    }

    /// Stays below the ~30s notification service extension budget so a slow download
    /// fails with a timeout error instead of the extension being terminated silently.
    static let downloadTimeout: TimeInterval = 25

    private static let maxPending = 50
    private static let maxPendingAge: TimeInterval = 7 * 24 * 60 * 60
    /// Entries younger than this may still be in flight from another process
    /// (app and extension share the same storage).
    private static let flushMinAge: TimeInterval = 35

    private static let lock = NSLock()
    private static var inFlight = Set<String>()
    private static var pathMonitor: AnyObject?
    private static var networkDescription = "network=unknown"

    // MARK: - Reporting

    static func report(_ category: Category, reason: String, url: String?, pushId: String?,
                       details: [(String, String)] = [],
                       _ path: String = #file, _ function: String = #function, _ line: Int = #line) {
        let logId = UUID().uuidString
        var fields: [(String, String)] = [
            ("category", category.rawValue),
            ("pushId", pushId ?? "nil"),
            ("reason", reason),
            ("url", url ?? "nil")
        ]
        fields.append(contentsOf: details)
        fields.append(("occurredAt", ISO8601DateFormatter().string(from: Date())))
        fields.append(("logId", logId))

        lock.lock()
        let network = networkDescription
        lock.unlock()

        let message = EMKey.pushImageLogPrefix + " " + fields.map(format).joined(separator: " ") + " " + network + proxyDescription()
        EMLog.error(message)

        let file = path.components(separatedBy: "/").last ?? path
        let entry: [String: Any] = [
            "id": logId,
            "message": message,
            "place": "\(file)/\(function)/\(line)",
            "createdAt": Date().timeIntervalSince1970
        ]

        lock.lock()
        var pending = loadPending()
        pending.append(entry)
        if pending.count > maxPending {
            pending.removeFirst(pending.count - maxPending)
        }
        savePending(pending)
        lock.unlock()

        send(entry)
    }

    /// Sends failures that previous runs could not deliver.
    static func flushPending() {
        let now = Date().timeIntervalSince1970
        lock.lock()
        var pending = loadPending()
        let count = pending.count
        pending.removeAll { now - ($0["createdAt"] as? Double ?? 0) > maxPendingAge }
        if pending.count != count {
            savePending(pending)
        }
        lock.unlock()

        pending
            .filter { now - ($0["createdAt"] as? Double ?? now) > flushMinAge }
            .forEach(send)
    }

    private static func send(_ entry: [String: Any]) {
        guard let id = entry["id"] as? String, var message = entry["message"] as? String else { return }

        lock.lock()
        guard inFlight.insert(id).inserted else {
            lock.unlock()
            return
        }
        lock.unlock()

        if let createdAt = entry["createdAt"] as? Double {
            let delay = Int(Date().timeIntervalSince1970 - createdAt)
            if delay > 60 {
                message += " deliveredLateSec=\(delay)"
            }
        }

        Euromsg.sendGraylogMessage(logLevel: EMKey.graylogLogLevelError, logMessage: message,
                                   logPlace: entry["place"] as? String ?? "") { handled in
            lock.lock()
            inFlight.remove(id)
            if handled {
                var pending = loadPending()
                pending.removeAll { ($0["id"] as? String) == id }
                savePending(pending)
            }
            lock.unlock()
        }
    }

    private static func loadPending() -> [[String: Any]] {
        return EMUserDefaultsUtils.retrieveUserDefaults(userKey: EMKey.pendingPushImageLogsKey) as? [[String: Any]] ?? []
    }

    private static func savePending(_ pending: [[String: Any]]) {
        if pending.isEmpty {
            EMUserDefaultsUtils.removeUserDefaults(userKey: EMKey.pendingPushImageLogsKey)
        } else {
            EMUserDefaultsUtils.saveUserDefaults(key: EMKey.pendingPushImageLogsKey, value: pending as AnyObject)
        }
    }

    private static func format(_ field: (String, String)) -> String {
        let value = field.1
        if value.isEmpty || value.contains(where: { $0.isWhitespace || $0 == "\"" }) {
            return "\(field.0)=\"\(value.replacingOccurrences(of: "\"", with: "'"))\""
        }
        return "\(field.0)=\(value)"
    }

    // MARK: - Network state

    /// Start before the download so the network state is known when a failure is reported.
    static func startNetworkMonitor() {
        guard #available(iOS 12.0, *) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let description = describe(path)
            lock.lock()
            networkDescription = description
            lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "com.euromsg.pushImage.network", qos: .utility))
        pathMonitor = monitor
    }

    @available(iOS 12.0, *)
    private static func describe(_ path: NWPath) -> String {
        var type = "none"
        if path.status == .satisfied {
            if path.usesInterfaceType(.wifi) {
                type = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                type = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                type = "ethernet"
            } else {
                type = "other"
            }
        }
        var status = "unknown"
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requiresConnection"
        @unknown default: break
        }
        var description = "network=\(type) networkStatus=\(status) expensive=\(path.isExpensive)"
        if #available(iOS 13.0, *) {
            description += " lowDataMode=\(path.isConstrained)"
        }
        return description
    }

    /// VPNs, proxies and DNS/content filters can make image hosts unreachable for single users.
    private static func proxyDescription() -> String {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return " proxy=unknown vpn=unknown"
        }
        let httpProxy = (settings[kCFNetworkProxiesHTTPEnable as String] as? Int) == 1
        let autoConfig = (settings[kCFNetworkProxiesProxyAutoConfigEnable as String] as? Int) == 1
        let scopedInterfaces = (settings["__SCOPED__"] as? [String: Any])?.keys.map { $0 } ?? []
        let vpn = scopedInterfaces.contains { name in
            ["tap", "tun", "ppp", "ipsec", "utun"].contains { name.hasPrefix($0) }
        }
        return " proxy=\(httpProxy || autoConfig) vpn=\(vpn)"
    }

    // MARK: - Classification

    static func category(forHTTPStatus statusCode: Int) -> Category {
        return statusCode >= 500 ? .server : .content
    }

    static func category(for error: Error) -> Category {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return .unknown }
        // The URL was already parsed before the request, so a "bad URL" carrying a CFStream
        // error comes from the connection layer (DNS, VPN, proxy, filter), not from the URL text.
        if nsError.code == NSURLErrorBadURL && nsError.userInfo["_kCFStreamErrorCodeKey"] != nil {
            return .network
        }
        switch nsError.code {
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL, NSURLErrorFileDoesNotExist,
             NSURLErrorAppTransportSecurityRequiresSecureConnection,
             NSURLErrorRedirectToNonExistentLocation, NSURLErrorHTTPTooManyRedirects:
            return .content
        case NSURLErrorBadServerResponse, NSURLErrorZeroByteResource, NSURLErrorCannotParseResponse,
             NSURLErrorCannotDecodeRawData, NSURLErrorCannotDecodeContentData,
             NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
            return .server
        case NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
             NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive, NSURLErrorDataNotAllowed,
             NSURLErrorSecureConnectionFailed, NSURLErrorCannotLoadFromNetwork:
            return .network
        default:
            return .unknown
        }
    }

    static func category(forAttachmentError error: Error) -> Category {
        let nsError = error as NSError
        guard nsError.domain == UNErrorDomain else { return .sdkDevice }
        switch UNError.Code(rawValue: nsError.code) {
        case .attachmentUnrecognizedType?, .attachmentInvalidFileSize?, .attachmentCorrupt?:
            return .content
        default:
            return .sdkDevice
        }
    }

    static func errorDetails(_ error: Error) -> [(String, String)] {
        let nsError = error as NSError
        var details = [("error", "\(nsError.domain)/\(nsError.code)"),
                       ("errorDescription", nsError.localizedDescription)]
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details.append(("underlyingError", "\(underlying.domain)/\(underlying.code)"))
        }
        if let streamCode = nsError.userInfo["_kCFStreamErrorCodeKey"] as? Int {
            let streamDomain = nsError.userInfo["_kCFStreamErrorDomainKey"] as? Int ?? 0
            details.append(("streamError", "\(streamDomain)/\(streamCode)"))
        }
        if #available(iOS 13.0, *), let reason = (error as? URLError)?.networkUnavailableReason {
            switch reason {
            case .cellular: details.append(("networkUnavailableReason", "cellular"))
            case .expensive: details.append(("networkUnavailableReason", "expensive"))
            case .constrained: details.append(("networkUnavailableReason", "lowDataMode"))
            @unknown default: details.append(("networkUnavailableReason", "\(reason.rawValue)"))
            }
        }
        return details
    }
}
