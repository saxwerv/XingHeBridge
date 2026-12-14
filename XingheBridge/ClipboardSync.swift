import Combine
import CryptoKit
import Foundation
import UIKit
import os

struct ClipboardPublishPayload: Codable {
    let eventId: String
    let sourceDeviceId: String
    let targetDeviceId: String
    let kind: String
    let text: String
    let createdAt: Double
    let expiresAt: Double
}

struct ClipboardPublishResponse: Codable {
    let ok: Bool
    let eventId: String?
    let epoch: UInt32?
    let cursor: UInt64?
    let expiresAt: Double?
    let duplicate: Bool?
    let error: String?
}

/// Shortcut / 本机调试使用的发布请求。它只进入 iPhone 的直连队列，
/// 不依赖 relay 配置。
struct ClipboardLocalPublishRequest: Codable, Sendable {
    let text: String
    let kind: String?
    let expiresAt: Double?
}

struct ClipboardDirectEvent: Sendable {
    let eventId: String
    let kind: String
    let text: String
    let cursor: UInt64
    let createdAt: Double
    let expiresAt: Double
}

/// iPhone 本地直连队列。华为收到 BLE 0x10 帧后直接从这里取正文，
/// 不再经过 PC relay。
final class ClipboardEventStore {
    static let shared = ClipboardEventStore()

    let epoch: UInt32 = UInt32.random(in: 1...UInt32.max)

    /// 保留最近 64 条。按 16 KB 上限计算，最坏约 1 MB 内存；
    /// Huawei 2 秒轮询一次，通常只会取到 1–2 条。
    private static let capacity = 64

    private let lock = NSLock()
    private var nextCursor: UInt64 = 1
    private var events: [ClipboardDirectEvent] = []

    private init() {}

    @discardableResult
    func publish(text: String, kind: String, expiresAt: Double) -> ClipboardDirectEvent {
        lock.lock()
        defer { lock.unlock() }
        let event = ClipboardDirectEvent(
            eventId: UUID().uuidString,
            kind: kind,
            text: text,
            cursor: nextCursor,
            createdAt: Date().timeIntervalSince1970 * 1000,
            expiresAt: expiresAt
        )
        nextCursor += 1
        events.append(event)
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
        return event
    }

    func snapshot(after: UInt64) -> (
        epoch: UInt32,
        events: [ClipboardDirectEvent],
        nextCursor: UInt64
    ) {
        snapshot(after: after, limit: 32)
    }

    func snapshot(after: UInt64, limit: Int) -> (
        epoch: UInt32,
        events: [ClipboardDirectEvent],
        nextCursor: UInt64
    ) {
        lock.lock()
        defer { lock.unlock() }
        let safeLimit = max(1, min(limit, Self.capacity))
        let pending = events
            .filter { $0.cursor > after }
            .prefix(safeLimit)
        return (epoch, Array(pending), nextCursor)
    }
}

enum ClipboardSyncError: LocalizedError {
    case notConfigured
    case invalidEndpoint
    case emptyClipboard
    case tooLarge
    case invalidResponse(String)
    case http(status: Int, message: String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先连接华为并收到直推端点，或配置 relay。"
        case .invalidEndpoint:
            return "华为或 relay 地址不是有效的 HTTP(S) URL。"
        case .emptyClipboard:
            return "剪贴板里没有文本。"
        case .tooLarge:
            return "剪贴板文本超过 16 KB，未同步。"
        case .invalidResponse(let message):
            return message
        case .http(let status, let message):
            return "HTTP \(status)：\(message)"
        case .rejected(let message):
            return message
        }
    }
}

/// 后台剪贴板探针与上传器。
///
/// iOS 不会把“其他 App 的剪贴板变化”作为可靠的唤醒事件交给第三方 App。
/// 这里利用现有 BLE 心跳回调检查 `changeCount`，只在变化时尝试读取；
/// 读取是否被系统允许必须在真机上验证，不能把成功当成平台保证。
@MainActor
final class ClipboardSync: ObservableObject {
    static let shared = ClipboardSync()

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Key.enabled)
            refreshStatus()
        }
    }
    @Published var directEnabled: Bool {
        didSet {
            defaults.set(directEnabled, forKey: Key.directEnabled)
            refreshStatus()
        }
    }
    @Published private(set) var status = "未开启"
    @Published private(set) var running = false
    @Published private(set) var lastProbe = "等待测试"
    @Published private(set) var lastReadAt: Date?
    @Published private(set) var lastReadCharacters = 0
    @Published private(set) var backgroundReads = 0
    @Published private(set) var lastPublishedAt: Date?
    @Published private(set) var lastError = ""

    private enum Key {
        static let enabled = "clipboardSyncEnabled"
        static let directEnabled = "clipboardDirectEnabled"
        static let lastPublishedHash = "clipboardLastPublishedHash"
    }

    private let defaults = UserDefaults.standard
    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "Clipboard")
    private let session: URLSession
    private let pasteboard = UIPasteboard.general
    private var lastChangeCount: Int
    private var lastPublishedHash: String?
    private var publishing = false
    private var pendingText: String?
    private var started = false
    private var pasteboardObserver: NSObjectProtocol?
    private let directStore = ClipboardEventStore.shared

    weak var ble: XingheBLE?

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Key.enabled)
        directEnabled = UserDefaults.standard.object(forKey: Key.directEnabled) as? Bool ?? true
        lastChangeCount = UIPasteboard.general.changeCount
        lastPublishedHash = UserDefaults.standard.string(forKey: Key.lastPublishedHash)

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func start() {
        guard !started else { return }
        started = true
        running = true
        // 冷启动时不要直接把当前值当成“已读基线”：用户可能刚在别的 App
        // 复制完再打开星河桥。已发送哈希会阻止旧内容重复发布。
        lastChangeCount = -1
        refreshStatus()
        logger.notice("clipboard sync started enabled=\(self.enabled, privacy: .public)")
        if pasteboardObserver == nil {
            pasteboardObserver = NotificationCenter.default.addObserver(
                forName: UIPasteboard.changedNotification,
                object: pasteboard,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handlePasteboardChangedNotification()
                }
            }
        }
        poll()
    }

    func stop() {
        guard started else {
            running = false
            status = "未开启"
            return
        }
        started = false
        running = false
        publishing = false
        pendingText = nil
        if let pasteboardObserver {
            NotificationCenter.default.removeObserver(pasteboardObserver)
            self.pasteboardObserver = nil
        }
        status = "未开启"
        logger.notice("clipboard sync stopped")
    }

    private func handlePasteboardChangedNotification() {
        guard started, enabled else { return }
        let changeCount = pasteboard.changeCount
        logger.notice(
            "clipboard changed notification state=\(UIApplication.shared.applicationState.rawValue) count=\(changeCount) last=\(self.lastChangeCount)"
        )
        guard changeCount != lastChangeCount else {
            logger.notice("clipboard changed notification ignored: stale count")
            return
        }
        readCurrentClipboard(changeCount: changeCount, reason: "剪贴板通知")
    }

    func attach(ble: XingheBLE) {
        self.ble = ble
    }

    /// 由 BLE 心跳的 CoreBluetooth 回调调用，切回主线程执行。
    nonisolated func pollFromBLEKeepalive() {
        Task { @MainActor [weak self] in
            guard let self, self.started else { return }
            self.poll()
        }
    }

    /// 用户在设置页主动触发，前台读取一次，用于验证粘贴板权限。
    func testRead() {
        let changeCount = pasteboard.changeCount
        readCurrentClipboard(changeCount: changeCount, reason: "手动测试", forcePublish: false)
    }

    /// URL/快捷指令使用的显式兜底：即使后台监听开关关闭，也发送当前剪贴板。
    func sendCurrentClipboardNow() {
        let changeCount = pasteboard.changeCount
        readCurrentClipboard(changeCount: changeCount, reason: "手动发送", forcePublish: true)
    }

    /// 供本机 Shortcut / 调试 HTTP 调用。直接进入直连队列并发送 BLE
    /// 门铃，不受“已发布哈希”去重影响，便于用户连续发布同一段文本。
    @discardableResult
    func publishExternal(
        text: String,
        kind requestedKind: String?,
        expiresAt: Double?
    ) throws -> ClipboardDirectEvent {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ClipboardSyncError.emptyClipboard
        }
        guard trimmed.utf8.count <= 16 * 1024 else {
            throw ClipboardSyncError.tooLarge
        }

        let kind: String
        switch requestedKind?.lowercased() {
        case "otp":
            kind = "otp"
        case "text":
            kind = "text"
        default:
            kind = Self.isOTP(trimmed) ? "otp" : "text"
        }
        let now = Date().timeIntervalSince1970 * 1000
        let ttl: Double = kind == "otp" ? 120_000 : 600_000
        let event = directStore.publish(
            text: trimmed,
            kind: kind,
            expiresAt: expiresAt ?? (now + ttl)
        )
        let hash = SHA256.hash(data: Data(trimmed.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        lastPublishedHash = hash
        defaults.set(hash, forKey: Key.lastPublishedHash)
        lastPublishedAt = Date()
        lastReadAt = Date()
        lastReadCharacters = trimmed.count
        lastError = ""
        status = "外部发布已写入直连队列（\(event.cursor)）"
        attemptDirectPush(event)
        logger.notice(
            "clipboard external publish epoch=\(self.directStore.epoch) cursor=\(event.cursor) kind=\(kind, privacy: .public)"
        )
        return event
    }

    private func attemptDirectPush(_ event: ClipboardDirectEvent) {
        Task { @MainActor in
            do {
                _ = try await ContinuityDelivery.shared.pushClipboard(
                    eventId: event.eventId,
                    text: event.text,
                    createdAt: Int64(event.createdAt),
                    config: ContinuityConfig.load()
                )
                status = "已直推华为 18082"
                logger.notice(
                    "clipboard external direct push ok event=\(event.eventId, privacy: .public)"
                )
            } catch {
                status = "直推失败，已写入 BLE 兜底队列（\(event.cursor)）"
                ble?.notifyClipboard(
                    epoch: directStore.epoch,
                    cursor: event.cursor,
                    isOTP: event.kind == "otp",
                    direct: true
                )
                logger.error(
                    "clipboard external direct push failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func poll() {
        guard started, enabled else { return }
        let changeCount = pasteboard.changeCount
        guard changeCount != lastChangeCount else { return }
        readCurrentClipboard(changeCount: changeCount, reason: "BLE 心跳")
    }

    private func readCurrentClipboard(
        changeCount: Int,
        reason: String,
        forcePublish: Bool = false
    ) {
        lastChangeCount = changeCount

        guard pasteboard.hasStrings else {
            lastProbe = "\(reason)：剪贴板变化，但没有文本"
            refreshStatus()
            return
        }

        guard let text = pasteboard.string, !text.isEmpty else {
            lastProbe = "\(reason)：系统未返回文本（可能被粘贴权限拦截）"
            lastError = "剪贴板读取被系统拦截或返回空值"
            refreshStatus()
            logger.notice("clipboard read unavailable reason=\(reason, privacy: .public)")
            return
        }

        lastReadAt = Date()
        lastReadCharacters = text.count
        backgroundReads += 1
        lastProbe = "\(reason)：成功读取 \(text.count) 字符"
        lastError = ""
        logger.notice("clipboard read ok reason=\(reason, privacy: .public) chars=\(text.count)")

        guard enabled || forcePublish else {
            refreshStatus()
            return
        }

        let settings = AppSettings.shared
        if !directEnabled && !settings.isConfigured {
            status = "已读取，但 relay 未配置"
            return
        }
        enqueuePublish(text: text, settings: settings)
    }

    private func enqueuePublish(text: String, settings: AppSettings) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.utf8.count <= 16 * 1024 else {
            lastError = ClipboardSyncError.tooLarge.localizedDescription
            refreshStatus()
            return
        }

        if publishing {
            pendingText = trimmed
            return
        }

        let hash = SHA256.hash(data: Data(trimmed.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        if hash == lastPublishedHash {
            return
        }

        let kind = Self.isOTP(trimmed) ? "otp" : "text"
        if directEnabled {
            publishing = true
            Task { @MainActor in
                defer {
                    publishing = false
                    drainPending(settings: settings)
                }
            let ttl: Double = kind == "otp" ? 120_000 : 600_000
            let event = directStore.publish(
                text: trimmed,
                kind: kind,
                expiresAt: Date().timeIntervalSince1970 * 1000 + ttl
            )
            do {
                _ = try await ContinuityDelivery.shared.pushClipboard(
                    eventId: event.eventId,
                    text: trimmed,
                    createdAt: Int64(event.createdAt),
                    config: ContinuityConfig.load()
                )
            lastPublishedHash = hash
            defaults.set(hash, forKey: Key.lastPublishedHash)
            lastPublishedAt = Date()
            lastError = ""
            status = "已写入 iPhone 直连队列（\(event.cursor)）"
            logger.notice(
                "clipboard direct epoch=\(self.directStore.epoch) cursor=\(event.cursor) kind=\(kind, privacy: .public)"
            )
            status = "已直推华为 18082"
            } catch {
                if settings.isConfigured {
                    do {
                        let response = try await postClipboard(
                            text: trimmed,
                            eventId: event.eventId,
                            settings: settings
                        )
                        guard let epoch = response.epoch,
                              let cursor = response.cursor else {
                            throw ClipboardSyncError.invalidResponse(
                                "relay response missing epoch/cursor"
                            )
                        }
                        lastPublishedHash = hash
                        defaults.set(hash, forKey: Key.lastPublishedHash)
                        lastPublishedAt = Date()
                        lastError = ""
                        status = "直推失败，已通过 relay 兜底"
                        ble?.notifyClipboard(
                            epoch: epoch,
                            cursor: cursor,
                            isOTP: kind == "otp",
                            direct: false
                        )
                        return
                    } catch {
                        logger.error(
                            "clipboard relay fallback failed: \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
                lastPublishedHash = hash
                defaults.set(hash, forKey: Key.lastPublishedHash)
                lastPublishedAt = Date()
                lastError = ""
                status = "直推失败，已写入 BLE 兜底队列（\(event.cursor)）"
                ble?.notifyClipboard(
                    epoch: directStore.epoch,
                    cursor: event.cursor,
                    isOTP: kind == "otp",
                    direct: true
                )
                logger.error(
                    "clipboard direct push failed, kept BLE fallback: \(error.localizedDescription, privacy: .public)"
                )
            }
            }
            return
        }

        publishing = true
        Task { @MainActor in
            defer {
                publishing = false
                drainPending(settings: settings)
            }

            var backgroundTask: UIBackgroundTaskIdentifier = .invalid
            backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "ClipboardUpload"
            ) {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }

            do {
                let response = try await postClipboard(
                    text: trimmed,
                    settings: settings
                )
                guard let epoch = response.epoch, let cursor = response.cursor else {
                    throw ClipboardSyncError.invalidResponse("relay 响应缺少 epoch/cursor。")
                }
                lastPublishedHash = hash
                defaults.set(hash, forKey: Key.lastPublishedHash)
                lastPublishedAt = Date()
                lastError = ""
                status = "已上传（epoch \(epoch)，cursor \(cursor)）"
                ble?.notifyClipboard(
                    epoch: epoch,
                    cursor: cursor,
                    isOTP: Self.isOTP(trimmed),
                    direct: false
                )
                logger.notice(
                    "clipboard uploaded epoch=\(epoch) cursor=\(cursor) kind=\(kind, privacy: .public)"
                )
            } catch {
                lastError = error.localizedDescription
                refreshStatus()
                logger.error(
                    "clipboard upload failed \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func drainPending(settings: AppSettings) {
        guard let text = pendingText else { return }
        pendingText = nil
        enqueuePublish(text: text, settings: settings)
    }

    private func postClipboard(
        text: String,
        eventId: String = UUID().uuidString,
        settings: AppSettings
    ) async throws -> ClipboardPublishResponse {
        guard settings.isConfigured else {
            throw ClipboardSyncError.notConfigured
        }
        guard let url = settings.endpointURL(path: "/clipboard/events") else {
            throw ClipboardSyncError.invalidEndpoint
        }

        let kind = Self.isOTP(text) ? "otp" : "text"
        let now = Date().timeIntervalSince1970 * 1000
        let ttl: Double = kind == "otp" ? 120_000 : 600_000
        let payload = ClipboardPublishPayload(
            eventId: eventId,
            sourceDeviceId: settings.deviceId.trimmingCharacters(in: .whitespacesAndNewlines),
            targetDeviceId: settings.clipboardTargetDeviceId
                .trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            text: text,
            createdAt: now,
            expiresAt: now + ttl
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(
            "Bearer \(settings.token.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClipboardSyncError.invalidResponse("relay 没有返回 HTTP 响应。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ClipboardSyncError.http(
                status: http.statusCode,
                message: Self.serverMessage(from: data)
            )
        }
        guard let decoded = try? JSONDecoder().decode(
            ClipboardPublishResponse.self,
            from: data
        ) else {
            throw ClipboardSyncError.invalidResponse("无法解析 relay 剪贴板响应。")
        }
        guard decoded.ok else {
            throw ClipboardSyncError.rejected(
                decoded.error ?? "relay 拒绝了剪贴板事件。"
            )
        }
        return decoded
    }

    private static func serverMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dictionary = object as? [String: Any],
           let error = dictionary["error"] as? String {
            return error
        }
        return String((String(data: data, encoding: .utf8) ?? "未知错误").prefix(300))
    }

    private func refreshStatus() {
        if !enabled {
            status = "未开启"
            return
        }
        if !lastError.isEmpty {
            status = "异常：\(lastError)"
            return
        }
        if lastPublishedAt != nil {
            status = "已开启，最近一次上传成功"
            return
        }
        if directEnabled {
            status = "已开启，等待剪贴板变化（局域网直连）"
        } else {
            status = AppSettings.shared.isConfigured
                ? "已开启，等待剪贴板变化"
                : "已开启，等待配置 relay"
        }
    }

    static func isOTP(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(
            of: #"^\d{4,8}$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return trimmed.range(
            of: #"(?i)(验证码|code|otp)[^\d]{0,12}\d{4,8}"#,
            options: .regularExpression
        ) != nil
    }
}
