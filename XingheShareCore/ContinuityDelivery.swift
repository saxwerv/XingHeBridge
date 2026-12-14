import Foundation
import Darwin

struct ContinuityConfig: Sendable {
    let baseURL: String
    let token: String
    let directBaseURL: String
    let directToken: String
    let sourceDeviceId: String
    let targetDeviceId: String

    static func load(defaults: UserDefaults? = nil) -> ContinuityConfig {
        let store = defaults ?? ContinuityShared.settingsDefaults
        return ContinuityConfig(
            baseURL: store.string(forKey: ContinuitySettingsKey.relayBaseURL)
                ?? "http://192.168.1.100:8788",
            token: store.string(forKey: ContinuitySettingsKey.relayToken) ?? "",
            directBaseURL: store.string(forKey: ContinuitySettingsKey.directBaseURL)
                ?? "http://192.168.43.1:18081",
            directToken: store.string(forKey: ContinuitySettingsKey.directToken)
                ?? "xhbr2026",
            sourceDeviceId: store.string(forKey: ContinuitySettingsKey.deviceId)
                ?? "iphone-demo",
            targetDeviceId: store.string(forKey: ContinuitySettingsKey.targetDeviceId)
                ?? "huawei-demo"
        )
    }

    var normalizedBaseURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    var isConfigured: Bool {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty,
              let components = URLComponents(string: normalizedBaseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            return false
        }
        return true
    }

    var normalizedDirectBaseURL: String {
        var value = directBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        guard var components = URLComponents(string: value) else {
            return value
        }
        components.port = 18081
        return components.string ?? value
    }

    /// Huawei receives clipboard pushes on the same host at 18082.
    var normalizedClipboardBaseURL: String {
        guard var components = URLComponents(
            string: normalizedDirectBaseURL
        ) else {
            return normalizedDirectBaseURL
        }
        components.port = 18082
        return components.string ?? normalizedDirectBaseURL
    }

    var isDirectConfigured: Bool {
        let trimmedToken = directToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty,
              let components = URLComponents(string: normalizedDirectBaseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            return false
        }
        return true
    }
}

/// 跨设备接续功能开关。App 与分享扩展都读取这个键；
/// 未开启时，分享面板不会替用户静默发送。
enum ContinuityFeatureFlag {
    private static let key = "xinghebridge.continuityEnabled"

    static var isEnabled: Bool {
        let store = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        return store.bool(forKey: key)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
        ContinuityShared.sharedDefaults?.set(enabled, forKey: key)
    }
}

/// A share can arrive while the main app is in the background with no active
/// feature. The BLE heartbeat consumes this flag and starts the iPhone:18081
/// listener needed by the file ticket before Huawei tries to download it.
enum ContinuityPendingStart {
    private static let key = "xinghebridge.continuityPendingStart"

    static func request() {
        UserDefaults.standard.set(true, forKey: key)
        ContinuityShared.sharedDefaults?.set(true, forKey: key)
    }

    static func consume() -> Bool {
        let store = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        let pending = store.bool(forKey: key)
        if pending {
            store.set(false, forKey: key)
            UserDefaults.standard.set(false, forKey: key)
        }
        return pending
    }
}

enum ContinuityEndpoint {
    static func url(baseURL: String, path: String) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        components.path = basePath + path
        components.queryItems = nil
        return components.url
    }
}

struct ContinuitySendResult: Sendable {
    let eventId: String?
    let cursor: UInt64?
    let epoch: UInt32?
    let expiresAt: Double?
    let duplicate: Bool
    let transport: String
}

struct ContinuityDrainReport: Sendable {
    let sent: Int
    let expired: Int
    let remaining: Int
    let error: String?
}

struct ContinuityProbeResult: Sendable {
    let port: UInt16
    let serverTime: Int64?
}

private struct ContinuityProbeResponse: Decodable {
    let ok: Bool
    let port: UInt16
    let serverTime: Int64?
}

enum ContinuityDeliveryError: LocalizedError, Sendable {
    case notConfigured
    case invalidEndpoint
    case invalidResponse(String)
    case http(status: Int, message: String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未收到华为端点，或直连 Token 为空。"
        case .invalidEndpoint:
            return "华为直连地址无效。"
        case .invalidResponse(let message):
            return message
        case .http(let status, let message):
            return "HTTP \(status)：\(message)"
        case .rejected(let message):
            return message
        }
    }
}

struct ContinuitySendResponse: Codable {
    let ok: Bool
    let eventId: String?
    let cursor: UInt64?
    let epoch: UInt32?
    let expiresAt: Double?
    let duplicate: Bool?
    let sharedItem: SharedItem?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case eventId
        case cursor
        case epoch
        case expiresAt
        case duplicate
        case sharedItem
        case error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        eventId = try? container.decode(String.self, forKey: .eventId)
        cursor = Self.decodeUInt64(container, key: .cursor)
        epoch = Self.decodeUInt32(container, key: .epoch)
        expiresAt = try? container.decode(Double.self, forKey: .expiresAt)
        duplicate = try? container.decode(Bool.self, forKey: .duplicate)
        sharedItem = try? container.decode(SharedItem.self, forKey: .sharedItem)
        error = try? container.decode(String.self, forKey: .error)
    }

    private static func decodeUInt64(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) -> UInt64? {
        if let value = try? container.decode(UInt64.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return UInt64(text)
        }
        return nil
    }

    private static func decodeUInt32(
        _ container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) -> UInt32? {
        if let value = try? container.decode(UInt32.self, forKey: key) {
            return value
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return UInt32(text)
        }
        return nil
    }
}

private struct ClipboardPushBody: Encodable {
    let eventId: String
    let kind: String
    let text: String
    let createdAt: Int64
}

private struct ContinuityPushFile: Encodable {
    let name: String
    let mime: String
    let size: Int
    let downloadUrl: String
    let token: String
}

private struct ContinuityPushBody: Encodable {
    let eventId: String
    let kind: String
    let appId: String
    let contentId: String
    let url: String?
    let title: String
    let text: String?
    let file: ContinuityPushFile?
    let sourceApp: String?
    let sourceDeviceId: String
    let targetDeviceId: String
    let nonce: String
    let createdAt: Int64
    let expiresAt: Int64
    let positionMs: Int?
}

/// Sends records to the relay and drains the App Group queue.
///
/// Success is only reported after an HTTP 2xx response whose body says
/// `ok: true`. The record stays queued until then.
final class ContinuityDelivery {
    static let shared = ContinuityDelivery()

    private let session: URLSession
    private let drainLock = NSLock()
    private var draining = false

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func send(
        _ envelope: ContinuityEnvelope,
        config: ContinuityConfig
    ) async throws -> ContinuitySendResult {
        if envelope.item.kind == .text {
            return try await pushClipboard(envelope, config: config)
        }
        return try await pushContinuity(envelope, config: config)
    }

    func pushContinuity(
        _ envelope: ContinuityEnvelope,
        config: ContinuityConfig
    ) async throws -> ContinuitySendResult {
        guard config.isDirectConfigured else {
            throw ContinuityDeliveryError.notConfigured
        }
        guard let url = Self.pushEndpoint(
            baseURL: config.normalizedDirectBaseURL,
            path: "/v1/continuity/push"
        ) else {
            throw ContinuityDeliveryError.invalidEndpoint
        }
        if envelope.item.kind == .file,
           Self.localIPv4Address() == nil {
            throw ContinuityDeliveryError.invalidEndpoint
        }
        return try await post(
            Self.continuityPushBody(envelope),
            url: url,
            token: config.directToken,
            transport: "huawei-18081"
        )
    }

    func pushClipboard(
        _ envelope: ContinuityEnvelope,
        config: ContinuityConfig
    ) async throws -> ContinuitySendResult {
        try await pushClipboard(
            eventId: envelope.record.id,
            text: envelope.item.value,
            createdAt: envelope.record.createdAt,
            config: config
        )
    }

    func probeHuawei(
        config: ContinuityConfig = ContinuityConfig.load()
    ) async throws -> ContinuityProbeResult {
        guard config.isDirectConfigured else {
            throw ContinuityDeliveryError.notConfigured
        }
        guard let url = Self.pushEndpoint(
            baseURL: config.normalizedDirectBaseURL,
            path: "/v1/continuity/probe"
        ) else {
            throw ContinuityDeliveryError.invalidEndpoint
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 4
        )
        request.httpMethod = "GET"
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(
            "Bearer \(config.directToken.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ContinuityDeliveryError.invalidResponse(
                "华为 probe 没有返回 HTTP 响应。"
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ContinuityDeliveryError.http(
                status: http.statusCode,
                message: Self.serverMessage(from: data)
            )
        }
        guard let decoded = try? JSONDecoder().decode(
            ContinuityProbeResponse.self,
            from: data
        ), decoded.ok else {
            throw ContinuityDeliveryError.invalidResponse(
                "无法解析华为 probe 响应。"
            )
        }
        guard decoded.port == 18081 else {
            throw ContinuityDeliveryError.rejected(
                "华为 probe 返回端口 \(decoded.port)，要求 18081。"
            )
        }
        return ContinuityProbeResult(
            port: decoded.port,
            serverTime: decoded.serverTime
        )
    }

    func pushClipboard(
        eventId: String,
        text: String,
        createdAt: Int64,
        config: ContinuityConfig
    ) async throws -> ContinuitySendResult {
        guard config.isDirectConfigured else {
            throw ContinuityDeliveryError.notConfigured
        }
        guard let url = Self.pushEndpoint(
            baseURL: config.normalizedClipboardBaseURL,
            path: "/v1/clipboard/push"
        ) else {
            throw ContinuityDeliveryError.invalidEndpoint
        }
        let body = ClipboardPushBody(
            eventId: eventId,
            kind: "text",
            text: text,
            createdAt: createdAt
        )
        return try await post(
            body,
            url: url,
            token: config.directToken,
            transport: "huawei-18082"
        )
    }

    /// Relay-only compatibility path for older deployments.
    func sendRelay(
        _ envelope: ContinuityEnvelope,
        config: ContinuityConfig
    ) async throws -> ContinuitySendResult {
        guard config.isConfigured else {
            throw ContinuityDeliveryError.notConfigured
        }
        guard let url = ContinuityEndpoint.url(
            baseURL: config.normalizedBaseURL,
            path: "/continuity/events"
        ) else {
            throw ContinuityDeliveryError.invalidEndpoint
        }
        let encoded = try JSONEncoder().encode(envelope)
        return try await postEncoded(
            encoded,
            url: url,
            token: config.token,
            transport: "relay"
        )
    }

    private func post<Body: Encodable>(
        _ body: Body,
        url: URL,
        token: String,
        transport: String
    ) async throws -> ContinuitySendResult {
        try await postEncoded(
            JSONEncoder().encode(body),
            url: url,
            token: token,
            transport: transport
        )
    }

    private func postEncoded(
        _ body: Data,
        url: URL,
        token: String,
        transport: String
    ) async throws -> ContinuitySendResult {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue(
            "Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ContinuityDeliveryError.invalidResponse(
                "\(transport) 没有返回 HTTP 响应。"
            )
        }
        let acceptedStatus = (200..<300).contains(http.statusCode)
            || http.statusCode == 409
        guard acceptedStatus else {
            throw ContinuityDeliveryError.http(
                status: http.statusCode,
                message: Self.serverMessage(from: data)
            )
        }
        guard let decoded = try? JSONDecoder().decode(
            ContinuitySendResponse.self,
            from: data
        ) else {
            throw ContinuityDeliveryError.invalidResponse(
                "无法解析 \(transport) 的 continuity 响应。"
            )
        }
        guard decoded.ok || (
            http.statusCode == 409 && decoded.duplicate == true
        ) else {
            throw ContinuityDeliveryError.rejected(
                decoded.error ?? "\(transport) 拒绝了 continuity 记录。"
            )
        }

        return ContinuitySendResult(
            eventId: decoded.eventId,
            cursor: decoded.cursor,
            epoch: decoded.epoch,
            expiresAt: decoded.expiresAt,
            duplicate: decoded.duplicate == true,
            transport: transport
        )
    }

    private static func pushEndpoint(
        baseURL: String,
        path endpointPath: String
    ) -> URL? {
        guard var components = URLComponents(string: baseURL) else {
            return nil
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path + endpointPath
        components.queryItems = nil
        return components.url
    }

    private static func continuityPushBody(
        _ envelope: ContinuityEnvelope
    ) -> ContinuityPushBody {
        let record = envelope.record
        let item = envelope.item
        let file: ContinuityPushFile?
        if item.kind == .file {
            let host = localIPv4Address() ?? "-"
            let filename = item.value.isEmpty ? "shared-file" : item.value
            file = ContinuityPushFile(
                name: filename,
                mime: item.mime ?? ContinuityFileStore.mime(for: filename),
                size: item.size ?? 0,
                downloadUrl:
                    "http://\(host):18081/v1/continuity/file" +
                    "?id=\(record.id)&t=xhbr2026",
                token: "xhbr2026"
            )
        } else {
            file = nil
        }
        return ContinuityPushBody(
            eventId: record.id,
            kind: item.kind.rawValue,
            appId: record.appId,
            contentId: record.contentId,
            url: item.kind == .url ? item.value : nil,
            title: record.title,
            text: item.kind == .text ? item.value : nil,
            file: file,
            sourceApp: item.sourceApp
                ?? (item.kind == .text ? "clipboard" : nil),
            sourceDeviceId: record.sourceDeviceId,
            targetDeviceId: record.targetDeviceId,
            nonce: record.nonce,
            createdAt: record.createdAt,
            expiresAt: record.expiresAt,
            positionMs: record.positionMs
        )
    }

    private static func localIPv4Address() -> String? {
        var bridgeCandidate: String?
        var wifiCandidate: String?
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let head = pointer else {
            return nil
        }
        defer { freeifaddrs(pointer) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            if let address = entry.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(address.pointee.sa_len)
                if getnameinfo(
                    address,
                    length,
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let ip = String(cString: host)
                    var name = ""
                    if let namePointer = entry.ifa_name {
                        name = String(cString: namePointer)
                    }
                    guard !ip.isEmpty,
                          ip != "127.0.0.1",
                          !ip.hasPrefix("169.254.") else {
                        cursor = entry.ifa_next
                        continue
                    }
                    if name.hasPrefix("bridge") {
                        if ip.hasPrefix("172.20.10.") {
                            return ip
                        }
                        bridgeCandidate = bridgeCandidate ?? ip
                    } else if name.hasPrefix("en"), wifiCandidate == nil {
                        wifiCandidate = ip
                    }
                }
            }
            cursor = entry.ifa_next
        }
        return bridgeCandidate ?? wifiCandidate
    }

    func drain(config: ContinuityConfig) async -> ContinuityDrainReport {
        let store = ContinuityStore.shared
        drainLock.lock()
        if draining {
            drainLock.unlock()
            return ContinuityDrainReport(
                sent: 0,
                expired: 0,
                remaining: store.pendingCount,
                error: nil
            )
        }
        draining = true
        drainLock.unlock()
        defer {
            drainLock.lock()
            draining = false
            drainLock.unlock()
        }
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        var sent = 0
        var expired = 0
        var lastError: String?

        for envelope in store.pendingEnvelopes() {
            let record = envelope.record
            if record.expiresAt <= now {
                store.removeQueued(id: record.id)
                ContinuityFileStore.remove(id: record.id)
                expired += 1
                continue
            }
            do {
                let result: ContinuitySendResult
                if envelope.item.kind == .text {
                    result = try await pushClipboard(envelope, config: config)
                } else {
                    result = try await pushContinuity(envelope, config: config)
                }
                store.markRelayed(id: record.id, eventId: result.eventId)
                sent += 1
            } catch {
                lastError = error.localizedDescription
                break
            }
        }

        return ContinuityDrainReport(
            sent: sent,
            expired: expired,
            remaining: store.pendingCount,
            error: lastError
        )
    }

    func retryPendingInBackground() {
        Task {
            _ = await drain(config: ContinuityConfig.load())
        }
    }

    func drainInBackground() {
        retryPendingInBackground()
    }

    private static func serverMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dictionary = object as? [String: Any],
           let error = dictionary["error"] as? String {
            return error
        }
        return String(
            (String(data: data, encoding: .utf8) ?? "未知错误").prefix(300)
        )
    }
}
