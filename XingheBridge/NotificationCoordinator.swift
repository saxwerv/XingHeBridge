import Foundation
import UIKit
import UserNotifications
import Combine
import os

private let backgroundNotificationLogger = Logger(
    subsystem: "com.example.xinghebridge",
    category: "BackgroundNotify"
)

@MainActor
final class NotificationCoordinator: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationCoordinator()

    @Published private(set) var authorizationStatus: String = "未知"
    @Published private(set) var scheduleMessage: String = ""
    @Published private(set) var lastScheduledEvent: BridgeEvent?
    @Published private(set) var receivedEvents: [BridgeEvent] = []
    @Published var lastOpenMessage: String = "尚未从通知打开 URL"
    @Published var lastOpenFailed: Bool = false
    @Published private(set) var pushStatus: String = "APNs 未注册（本地 Demo 不需要）"
    @Published private(set) var pushToken: String = ""
    private static let receivedEventsKey = "xinghebridge.receivedHuaweiEvents"

    private var center: UNUserNotificationCenter {
        UNUserNotificationCenter.current()
    }
    private let stage0Logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "Stage0"
    )

    override init() {
        super.init()
        center.delegate = self
        if let data = UserDefaults.standard.data(
            forKey: Self.receivedEventsKey
        ), let stored = try? JSONDecoder().decode(
            [BridgeEvent].self,
            from: data
        ) {
            receivedEvents = stored
        }
        Task { await refreshAuthorization() }
    }

    func refreshAuthorization() async {
        let settings = await center.notificationSettings()
        authorizationStatus = Self.describe(settings.authorizationStatus)
        if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
            // Registering twice is harmless; the system hands back the same token.
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorization()
            if !granted {
                scheduleMessage = "通知权限未授予。请到“设置 → 星河桥 → 通知”里允许通知。"
            } else {
                UIApplication.shared.registerForRemoteNotifications()
            }
            return granted
        } catch {
            scheduleMessage = "申请通知权限失败：\(error.localizedDescription)"
            return false
        }
    }

    func scheduleXingheInvite() async {
        await schedule(BridgeEvent(
            eventId: UUID().uuidString,
            title: "来自华为手机的分享邀请",
            body: "点按打开星河桥",
            targetURL: "xinghebridge://open",
            deviceId: nil,
            createdAt: nil
        ))
    }

    func scheduleStage0Invite(
        sequence: UInt32,
        receivedAt: Date,
        appState: String
    ) async {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            stage0Logger.error(
                "[STAGE0] notification_blocked seq=\(sequence) auth=\(settings.authorizationStatus.rawValue) app_state=\(appState, privacy: .public)"
            )
            scheduleMessage = "收到阶段 0 触发，但通知未授权"
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "一碰传 · 阶段 0 唤醒"
        content.body = "触发 #\(sequence)，点按查看接收页"
        content.sound = .default
        content.threadIdentifier = "stage0-wake"
        content.interruptionLevel = .active
        content.userInfo = [
            "stage0": true,
            "sequence": Int(sequence),
            "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt),
            "targetURL": "xinghebridge://open"
        ]

        let request = UNNotificationRequest(
            identifier: "stage0-\(sequence)-\(Stage0Diagnostics.unixMilliseconds(receivedAt))",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            let elapsedMs = Int(Date().timeIntervalSince(receivedAt) * 1000)
            stage0Logger.notice(
                "[STAGE0] notification_added seq=\(sequence) latency_ms=\(elapsedMs) app_state=\(appState, privacy: .public)"
            )
            scheduleMessage = "阶段 0 通知已投递（#\(sequence)）"
        } catch {
            stage0Logger.error(
                "[STAGE0] notification_add_failed seq=\(sequence) error=\(error.localizedDescription, privacy: .public)"
            )
            scheduleMessage = "阶段 0 通知投递失败：\(error.localizedDescription)"
        }
    }

    /// 华为通过 BLE 0x11 请求同步时投递。真正读取剪贴板的是 Shortcuts
    /// 通知自动化，而不是本 App；这样才能绕开后台 changeCount 不更新的问题。
    func scheduleClipboardSyncRequest(
        nonce: UInt32,
        receivedAt: Date,
        appState: String
    ) async {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            stage0Logger.error(
                "[XHBR] clipboard_sync_notification_blocked nonce=\(nonce) auth=\(settings.authorizationStatus.rawValue) app_state=\(appState, privacy: .public)"
            )
            scheduleMessage = "收到剪贴板同步请求，但通知未授权。请到设置里允许星河桥通知。"
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "剪贴板同步"
        content.body = "华为请求同步（#\(nonce)）"
        content.sound = .default
        content.threadIdentifier = "xhbr-clipboard-sync"
        content.interruptionLevel = .active
        content.userInfo = [
            "xhbr.clipboardSync": true,
            "syncNonce": Int(nonce),
            "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt)
        ]

        let request = UNNotificationRequest(
            identifier: "xhbr-clipboard-sync-\(nonce)-\(Stage0Diagnostics.unixMilliseconds(receivedAt))",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            let elapsedMs = Int(Date().timeIntervalSince(receivedAt) * 1000)
            stage0Logger.notice(
                "[XHBR] clipboard_sync_notification_added nonce=\(nonce) latency_ms=\(elapsedMs) app_state=\(appState, privacy: .public)"
            )
            scheduleMessage = "剪贴板同步通知已投递（#\(nonce)）"
        } catch {
            stage0Logger.error(
                "[XHBR] clipboard_sync_notification_failed nonce=\(nonce) error=\(error.localizedDescription, privacy: .public)"
            )
            scheduleMessage = "剪贴板同步通知投递失败：\(error.localizedDescription)"
        }
    }

    /// BLE 回调发生在 CoreBluetooth 的后台队列。这个入口不能依赖主线程，
    /// 否则 App 在后台时 Task { @MainActor } 可能一直不执行，通知永远不会投递。
    nonisolated static func postBackgroundNotification(
        nonce: UInt32,
        clipboardSync: Bool,
        receivedAt: Date,
        appState: String
    ) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            backgroundNotificationLogger.error(
                "[XHBR] background_notification_blocked nonce=\(nonce) auth=\(settings.authorizationStatus.rawValue) app_state=\(appState, privacy: .public)"
            )
            return
        }

        let content = UNMutableNotificationContent()
        if clipboardSync {
            content.title = "剪贴板同步"
            content.body = "华为请求同步（#\(nonce)）"
            content.threadIdentifier = "xhbr-clipboard-sync"
            content.userInfo = [
                "xhbr.clipboardSync": true,
                "syncNonce": Int(nonce),
                "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt)
            ]
        } else {
            content.title = "一碰传 · 阶段 0 唤醒"
            content.body = "触发 #\(nonce)"
            content.threadIdentifier = "stage0-wake"
            content.userInfo = [
                "stage0": true,
                "sequence": Int(nonce),
                "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt),
                "targetURL": "xinghebridge://open"
            ]
        }
        content.sound = .default
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: "xhbr-bg-\(nonce)-\(Stage0Diagnostics.unixMilliseconds(receivedAt))",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            let elapsedMs = Int(Date().timeIntervalSince(receivedAt) * 1000)
            backgroundNotificationLogger.notice(
                "[XHBR] background_notification_added nonce=\(nonce) clipboard=\(clipboardSync) latency_ms=\(elapsedMs) app_state=\(appState, privacy: .public)"
            )
        } catch {
            backgroundNotificationLogger.error(
                "[XHBR] background_notification_failed nonce=\(nonce) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Called directly from CoreBluetooth's background queue. Do not wrap this
    /// in an unstructured Task: while the app is backgrounded the process may
    /// be suspended before that Task gets a chance to run.
    nonisolated static func postContentNotificationNow(
        eventId: String,
        title: String,
        body: String,
        targetURL: String,
        receivedAt: Date,
        appState: String
    ) {
        let resolvedTitle = title.isEmpty ? "星河桥 · 华为分享" : title
        let content = UNMutableNotificationContent()
        content.title = resolvedTitle
        content.body = body
        content.sound = .default
        content.threadIdentifier = "xinghe-content"
        content.interruptionLevel = .active
        content.userInfo = [
            "targetURL": targetURL,
            "eventId": eventId,
            "title": resolvedTitle,
            "body": body,
            "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt)
        ]
        let request = UNNotificationRequest(
            identifier: "xinghe-content-\(eventId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                backgroundNotificationLogger.error(
                    "[XHBR] content_notification_failed event=\(eventId, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            } else {
                backgroundNotificationLogger.notice(
                    "[XHBR] content_notification_added event=\(eventId, privacy: .public) app_state=\(appState, privacy: .public)"
                )
            }
        }
        let event = BridgeEvent(
            eventId: eventId,
            title: resolvedTitle,
            body: body,
            targetURL: targetURL,
            deviceId: nil,
            createdAt: receivedAt.timeIntervalSince1970
        )
        rememberReceivedEvent(event)
        Task { @MainActor in
            NotificationCoordinator.shared.lastScheduledEvent = event
            NotificationCoordinator.shared.receivedEvents =
                NotificationCoordinator.loadReceivedEvents()
            NotificationCoordinator.shared.scheduleMessage =
                "已投递通知：\(resolvedTitle)"
        }
    }

    nonisolated private static func rememberReceivedEvent(
        _ event: BridgeEvent
    ) {
        var events = loadReceivedEvents()
        events.removeAll { $0.eventId == event.eventId }
        events.insert(event, at: 0)
        if events.count > 20 {
            events = Array(events.prefix(20))
        }
        if let data = try? JSONEncoder().encode(events) {
            UserDefaults.standard.set(data, forKey: receivedEventsKey)
        }
    }

    nonisolated private static func loadReceivedEvents() -> [BridgeEvent] {
        guard let data = UserDefaults.standard.data(
            forKey: receivedEventsKey
        ), let events = try? JSONDecoder().decode(
            [BridgeEvent].self,
            from: data
        ) else {
            return []
        }
        return events
    }

    func clearReceivedEvents() {
        receivedEvents = []
        UserDefaults.standard.removeObject(
            forKey: Self.receivedEventsKey
        )
    }

    func reloadReceivedEvents() {
        receivedEvents = Self.loadReceivedEvents()
    }

    private func recordReceivedEvent(_ event: BridgeEvent) {
        Self.rememberReceivedEvent(event)
        receivedEvents = Self.loadReceivedEvents()
    }

    /// A Huawei -> iPhone content push arrives on CoreBluetooth's background
    /// queue. Scheduling it through the main actor can stall while the app is
    /// backgrounded, so deliver the local notification from this nonisolated
    /// path first and only then update UI state on the main actor.
    nonisolated static func postContentNotification(
        eventId: String,
        title: String,
        body: String,
        targetURL: String,
        receivedAt: Date,
        appState: String
    ) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        default:
            backgroundNotificationLogger.error(
                "[XHBR] content_notification_blocked event=\(eventId, privacy: .public) auth=\(settings.authorizationStatus.rawValue) app_state=\(appState, privacy: .public)"
            )
            return false
        }

        let resolvedTitle = title.isEmpty ? "星河桥 · 华为分享" : title
        let content = UNMutableNotificationContent()
        content.title = resolvedTitle
        content.body = body
        content.sound = .default
        content.threadIdentifier = "xinghe-content"
        content.interruptionLevel = .active
        content.userInfo = [
            "targetURL": targetURL,
            "eventId": eventId,
            "title": resolvedTitle,
            "body": body,
            "receivedAtMs": Stage0Diagnostics.unixMilliseconds(receivedAt)
        ]

        let request = UNNotificationRequest(
            identifier: "xinghe-content-\(eventId)",
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
            let latencyMs = Int(Date().timeIntervalSince(receivedAt) * 1000)
            backgroundNotificationLogger.notice(
                "[XHBR] content_notification_added event=\(eventId, privacy: .public) latency_ms=\(latencyMs) app_state=\(appState, privacy: .public)"
            )
            // The notification is already in Notification Center. This UI
            // bookkeeping must never delay or block the delivery path.
            Task { @MainActor in
                NotificationCoordinator.shared.lastScheduledEvent = BridgeEvent(
                    eventId: eventId,
                    title: resolvedTitle,
                    body: body,
                    targetURL: targetURL,
                    deviceId: AppSettings.shared.deviceId,
                    createdAt: receivedAt.timeIntervalSince1970
                )
                NotificationCoordinator.shared.scheduleMessage =
                    "已投递通知：\(resolvedTitle)"
            }
            return true
        } catch {
            backgroundNotificationLogger.error(
                "[XHBR] content_notification_failed event=\(eventId, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    @discardableResult
    func schedule(_ event: BridgeEvent) async -> Bool {
        recordReceivedEvent(event)
        let granted = await ensureAuthorization()
        guard granted else {
            scheduleMessage = "收到事件，但没有通知权限，未排程通知。"
            return false
        }

        let content = UNMutableNotificationContent()
        content.title = event.title
        content.body = event.body
        content.sound = .default
        content.threadIdentifier = "xinghe-demo"
        content.userInfo = [
            "targetURL": event.targetURL,
            "eventId": event.eventId,
            "title": event.title,
            "body": event.body
        ]

        let request = UNNotificationRequest(
            identifier: "xinghe-\(event.eventId)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.6, repeats: false)
        )

        do {
            try await center.add(request)
            lastScheduledEvent = event
            scheduleMessage = "已交给 iOS 通知中心：\(event.title)"
            return true
        } catch {
            scheduleMessage = "排程通知失败：\(error.localizedDescription)"
            return false
        }
    }

    func handleNotificationTap(targetURL: String) {
        let trimmed = targetURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastOpenFailed = true
            lastOpenMessage = "通知里没有 targetURL，无法打开目标 App。请在华为端重新配置。"
            return
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            lastOpenFailed = true
            lastOpenMessage = "targetURL 不是合法的绝对 URL：\(trimmed)"
            return
        }
        if ["javascript", "file", "data"].contains(scheme) {
            lastOpenFailed = true
            lastOpenMessage = "出于安全原因，拒绝打开 \(scheme): URL。"
            return
        }

        // Text-only events use xinghebridge://open. The notification tap has
        // already launched this app, so opening our own scheme again would at
        // best be a no-op and at worst relaunch the app. Treat it as success.
        if scheme == "xinghebridge" {
            lastOpenFailed = false
            lastOpenMessage = "已打开星河桥"
            Stage0Diagnostics.log("notification_tap_app_scheme target=\(trimmed)")
            return
        }

        lastOpenFailed = false
        lastOpenMessage = "正在打开：\(trimmed)"
        Stage0Diagnostics.log("notification_tap_open target=\(trimmed)")
        Task {
            // A notification tap can cold-start the app. Give UIKit a moment to
            // become active before asking it to open another URL.
            for _ in 0..<20 where UIApplication.shared.applicationState != .active {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            await open(url: url)
        }
    }

    /// A Huawei text push has no external target URL. Extract the first public
    /// link when present; otherwise copy the text so the tap has a real result
    /// instead of only bringing the app to the foreground.
    func handleTextNotification(body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastOpenFailed = true
            lastOpenMessage = "通知里没有可用的文本"
            return
        }
        if let range = trimmed.range(
            of: #"https?://[^\s]+"#,
            options: .regularExpression
        ) {
            let candidate = String(trimmed[range])
            if let url = URL(string: candidate),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                lastOpenFailed = false
                lastOpenMessage = "正在打开文本中的链接：\(candidate)"
                Stage0Diagnostics.log("text_notification_open target=\(candidate)")
                Task {
                    for _ in 0..<20
                    where UIApplication.shared.applicationState != .active {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                    }
                    await open(url: url)
                }
                return
            }
        }
        UIPasteboard.general.string = trimmed
        lastOpenFailed = false
        lastOpenMessage = "已复制华为分享的文本"
        Stage0Diagnostics.log("text_notification_copied chars=\(trimmed.count)")
    }

    func recordOpenedURL(_ url: URL) {
        lastOpenFailed = false
        lastOpenMessage = "Bridge 已收到 URL 回调：\(url.absoluteString)"
    }

    func handleRemotePayload(_ userInfo: [AnyHashable: Any]) {
        if let rawEvent = userInfo["event"] as? [String: Any],
           JSONSerialization.isValidJSONObject(rawEvent),
           let data = try? JSONSerialization.data(withJSONObject: rawEvent),
           let event = try? JSONDecoder().decode(BridgeEvent.self, from: data) {
            if hasVisibleAPSAlert(userInfo) {
                lastScheduledEvent = event
                recordReceivedEvent(event)
                scheduleMessage = "系统远程通知已显示：\(event.title)"
                return
            }
            Task { await schedule(event) }
            return
        }

        let aps = userInfo["aps"] as? [String: Any]
        let alert = aps?["alert"] as? [String: Any]
        let title = (alert?["title"] as? String)
            ?? (userInfo["title"] as? String)
            ?? "星河互联"
        let body = (alert?["body"] as? String)
            ?? (userInfo["body"] as? String)
            ?? "收到一条跨设备事件"
        let targetURL = (userInfo["targetURL"] as? String) ?? ""
        let eventId = (userInfo["eventId"] as? String) ?? UUID().uuidString
        let event = BridgeEvent(
            eventId: eventId,
            title: title,
            body: body,
            targetURL: targetURL,
            deviceId: userInfo["deviceId"] as? String,
            createdAt: nil
        )
        if hasVisibleAPSAlert(userInfo) {
            lastScheduledEvent = event
            recordReceivedEvent(event)
            scheduleMessage = "系统远程通知已显示：\(title)"
            return
        }
        Task { await schedule(event) }
    }

    private func hasVisibleAPSAlert(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let aps = userInfo["aps"] as? [String: Any] else {
            return false
        }
        return aps["alert"] != nil
    }

    func setPushStatus(_ value: String) {
        pushStatus = value
    }

    /// The APNs device token, kept for display and for the relay registration.
    func setPushToken(_ hex: String) {
        pushToken = hex
        pushStatus = hex.isEmpty ? "APNs 未返回 token" : "APNs token 已获取：\(hex.prefix(12))…"
    }

    private func ensureAuthorization() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            authorizationStatus = Self.describe(settings.authorizationStatus)
            return true
        case .notDetermined:
            return await requestAuthorization()
        case .denied:
            authorizationStatus = "已拒绝"
            return false
        @unknown default:
            authorizationStatus = "未知"
            return false
        }
    }

    private func open(url: URL) async {
        let originalScheme = url.scheme?.lowercased() ?? ""
        var normalizedURL = url
        if originalScheme == "http",
           var components = URLComponents(
               url: url,
               resolvingAgainstBaseURL: false
           ) {
            components.scheme = "https"
            if let https = components.url {
                normalizedURL = https
            }
        }
        let scheme = normalizedURL.scheme?.lowercased() ?? originalScheme
        // For an HTTPS link, require a real Universal Link instead of silently
        // opening Safari on the first attempt. If no app claims it, try the
        // native scheme and finally Safari so a tap is never a dead end.
        let opened: Bool = await openRaw(
            normalizedURL,
            universalLinksOnly: scheme == "https"
        )

        if opened {
            lastOpenFailed = false
            if scheme == "xinghebridge" {
                lastOpenMessage = "系统已接受并打开 \(url.absoluteString)（bridge 自己注册的自测 scheme）。"
            } else {
                lastOpenMessage = "已请求 iOS 打开：\(url.absoluteString)。"
            }
            return
        }

        if scheme == "https" {
            if let native = Self.nativeFallback(for: normalizedURL),
               UIApplication.shared.canOpenURL(native) {
                let nativeOpened = await openRaw(
                    native,
                    universalLinksOnly: false
                )
                if nativeOpened {
                    lastOpenFailed = false
                    lastOpenMessage = "已用原生 App 打开：\(native.absoluteString)"
                    return
                }
            }
            let safariOpened = await openRaw(
                url,
                universalLinksOnly: false
            )
            if safariOpened {
                lastOpenFailed = false
                lastOpenMessage = "已在浏览器打开：\(url.absoluteString)"
                return
            }
        }

        lastOpenFailed = true
        if scheme == "https" {
            lastOpenMessage = "打开失败：该 HTTPS 地址没有匹配到已安装 App 的 Universal Link，浏览器也未能打开。"
        } else {
            lastOpenMessage = "打开失败：iOS 不认识 \(scheme): 这个 scheme。请在华为端确认目标 App 已安装。"
        }
    }

    private func openRaw(
        _ url: URL,
        universalLinksOnly: Bool
    ) async -> Bool {
        var options: [UIApplication.OpenExternalURLOptionsKey: Any] = [:]
        if universalLinksOnly {
            options[.universalLinksOnly] = true
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            UIApplication.shared.open(url, options: options) { success in
                continuation.resume(returning: success)
            }
        }
    }

    private static func nativeFallback(for url: URL) -> URL? {
        let host = url.host?.lowercased() ?? ""
        if host == "applink.changdunovel.com" {
            return URL(string: "dragon8662://")
        }
        if host == "v.douyin.com" {
            return URL(string: "snssdk1128://")
        }
        if host == "xhslink.com" ||
            (host == "www.xiaohongshu.com" &&
                (url.path.hasPrefix("/discovery/item/") ||
                 url.path.hasPrefix("/explore/"))) {
            return URL(string: "xhsdiscover://")
        }
        if (host == "3.cn" || host == "jd.cn") &&
            url.path.hasPrefix("/v/") {
            return URL(string: "openApp.jdMobile://")
        }
        if host == "item.taobao.com" &&
            url.path.hasPrefix("/item.htm") {
            return URL(string: "taobao://")
        }
        if host == "b23.tv" {
            // Short links need the server-side redirect. Opening the Bilibili
            // home page would silently lose the target video; let Safari
            // resolve the short link instead.
            return nil
        }
        if host.hasSuffix("bilibili.com") {
            let text = url.absoluteString
            if let range = text.range(of: "video/") {
                let id = String(text[range.upperBound...])
                    .split(separator: "?")
                    .first
                    .map(String.init) ?? ""
                if id.hasPrefix("BV") || id.hasPrefix("av") {
                    if let components = URLComponents(
                        url: url,
                        resolvingAgainstBaseURL: false
                    ) {
                        let keep = Set(["p", "t", "start"])
                        let query = (components.queryItems ?? []).filter {
                            keep.contains($0.name)
                        }
                        if !query.isEmpty {
                            var native = URLComponents(
                                string: "bilibili://video/\(id)"
                            )
                            native?.queryItems = query
                            if let built = native?.url {
                                return built
                            }
                        }
                    }
                    return URL(string: "bilibili://video/\(id)")
                }
            }
            return URL(string: "bilibili://")
        }
        return nil
    }

    private static func describe(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined:
            return "未询问"
        case .denied:
            return "已拒绝"
        case .authorized:
            return "已允许"
        case .provisional:
            return "临时允许"
        case .ephemeral:
            return "临时会话"
        @unknown default:
            return "未知"
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        let userInfo = response.notification.request.content.userInfo
        // Remote alerts carry "targetURL"; older local ones use the same key.
        let targetURL = (userInfo["targetURL"] as? String)
            ?? (userInfo["url"] as? String)
            ?? ""
        let body = (userInfo["body"] as? String) ?? ""
        guard !targetURL.isEmpty else {
            completionHandler()
            return
        }
        if targetURL == "xinghebridge://open" {
            Task { @MainActor [weak self] in
                self?.handleTextNotification(body: body)
            }
            completionHandler()
            return
        }
        Task { @MainActor [weak self] in
            self?.handleNotificationTap(targetURL: targetURL)
        }
        completionHandler()
    }
}

/// Legacy Huawei-side inbox client. v3 delivers Huawei -> iPhone URL/text over
/// the BLE content-push frame; the active app path must not call this client.
@MainActor
final class HuaweiInboxClient {
    static let shared = HuaweiInboxClient()

    private let cursorKey = "huaweiInboxCursor"
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "HuaweiInbox"
    )
    private let session: URLSession
    private var polling = false
    private var lastPollAt: Date = .distantPast

    private struct InboxResponse: Decodable {
        let ok: Bool
        let epoch: Int
        let events: [InboxEvent]
        let nextCursor: String?
    }

    private struct InboxEvent: Decodable {
        let id: String
        let canonicalUrl: String
        let title: String
        let createdAt: Double?
        let sharedItem: InboxItem?
    }

    private struct InboxItem: Decodable {
        let kind: String?
        let value: String?
        let title: String?
        let mime: String?
        let size: Double?
    }

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func poll() async {
        guard !polling else { return }
        let now = Date()
        if now.timeIntervalSince(lastPollAt) < 3 {
            return
        }
        lastPollAt = now
        polling = true
        defer { polling = false }

        let store = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        let base = (store.string(forKey: ContinuitySettingsKey.directBaseURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let token = (store.string(forKey: ContinuitySettingsKey.directToken) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceId = (store.string(forKey: ContinuitySettingsKey.targetDeviceId) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !token.isEmpty,
              var components = URLComponents(string: base) else {
            return
        }

        let after = store.integer(forKey: cursorKey)
        components.path = components.path.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        components.path = "/" + components.path + "/v1/continuity/inbox"
        components.queryItems = [
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "after", value: String(after))
        ]
        guard let url = components.url else { return }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return
            }
            let inbox = try JSONDecoder().decode(InboxResponse.self, from: data)
            guard inbox.ok else { return }
            for event in inbox.events {
                let target = (event.sharedItem?.value ?? event.canonicalUrl)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let kind = event.sharedItem?.kind ?? "url"
                if kind == "text" {
                    guard !target.isEmpty else { continue }
                    let scheduledText =
                        await NotificationCoordinator.shared.schedule(BridgeEvent(
                            eventId: event.id,
                            title: "星河桥 · 华为文本",
                            body: target,
                            targetURL: "xinghebridge://open",
                            deviceId: deviceId.isEmpty ? nil : deviceId,
                            createdAt: event.createdAt
                        ))
                    guard scheduledText else { continue }
                    await ack(
                        base: base,
                        token: token,
                        deviceId: deviceId,
                        epoch: inbox.epoch,
                        eventId: event.id
                    )
                    continue
                }
                if kind == "file" {
                    let fileName = event.sharedItem?.value ?? "华为文件"
                    guard let saved = await downloadFile(
                        base: base,
                        token: token,
                        id: event.id,
                        fileName: fileName
                    ) else {
                        continue
                    }
                    let scheduledFile =
                        await NotificationCoordinator.shared.schedule(BridgeEvent(
                            eventId: event.id,
                            title: "星河桥 · 华为文件",
                            body: saved.lastPathComponent,
                            targetURL: "xinghebridge://open",
                            deviceId: deviceId.isEmpty ? nil : deviceId,
                            createdAt: event.createdAt
                        ))
                    guard scheduledFile else { continue }
                    await ack(
                        base: base,
                        token: token,
                        deviceId: deviceId,
                        epoch: inbox.epoch,
                        eventId: event.id
                    )
                    continue
                }
                guard URL(string: target) != nil else { continue }
                let title = event.title.isEmpty
                    ? "华为分享的链接"
                    : event.title
                let scheduled = await NotificationCoordinator.shared.schedule(BridgeEvent(
                    eventId: event.id,
                    title: "星河桥 · 华为分享",
                    body: title,
                    targetURL: target,
                    deviceId: deviceId.isEmpty ? nil : deviceId,
                    createdAt: event.createdAt
                ))
                guard scheduled else { continue }
                await ack(
                    base: base,
                    token: token,
                    deviceId: deviceId,
                    epoch: inbox.epoch,
                    eventId: event.id
                )
            }
            if let next = inbox.nextCursor, let value = Int(next) {
                store.set(value, forKey: cursorKey)
            }
        } catch {
            logger.debug(
                "huawei inbox poll failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func ack(
        base: String,
        token: String,
        deviceId: String,
        epoch: Int,
        eventId: String
    ) async {
        guard var components = URLComponents(string: base) else { return }
        components.path = components.path.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        components.path = "/" + components.path + "/v1/continuity/ack"
        components.queryItems = [URLQueryItem(name: "t", value: token)]
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "deviceId": deviceId,
            "epoch": epoch,
            "eventId": eventId
        ])
        _ = try? await session.data(for: request)
    }

    private func downloadFile(
        base: String,
        token: String,
        id: String,
        fileName: String
    ) async -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        components.path = components.path.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        components.path = "/" + components.path + "/v1/continuity/file"
        components.queryItems = [
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "id", value: id)
        ]
        guard let url = components.url else { return nil }
        do {
            let (temp, response) = try await session.download(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            let directory = InboxRouter.inboxURL
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let safe = fileName.replacingOccurrences(
                of: "[\\\\/:*?\"<>|]",
                with: "_",
                options: .regularExpression
            )
            let destination = directory.appendingPathComponent(
                "\(Int(Date().timeIntervalSince1970))-" +
                "\(UUID().uuidString.prefix(8))-" +
                "\(safe.isEmpty ? "file" : safe)"
            )
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temp, to: destination)
            return destination
        } catch {
            logger.debug(
                "huawei file download failed: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }
}
