import UIKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Stage0Diagnostics.recordLaunch()
        let buildFingerprint = Bundle.main.object(
            forInfoDictionaryKey: "XHBRBuildFingerprint"
        ) as? String ?? "-"
        Stage0Diagnostics.log("build_fingerprint \(buildFingerprint)")
        if let launchOptions {
            let keys = launchOptions.keys.map(\.rawValue).sorted().joined(separator: ",")
            Stage0Diagnostics.log("launch_options keys=\(keys)")
        }
        UNUserNotificationCenter.current().delegate = NotificationCoordinator.shared
        let bluetooth = XingheBLE.shared
        ModuleManager.shared.prepareForLaunch()
        bluetooth.onInvite = { sequence, receivedAt in
            let state = Stage0Diagnostics.applicationState()
            Task { @MainActor in
                let clipboardRequest = sequence & 0x80000000 != 0
                if clipboardRequest, !ModuleManager.shared.clipboardFeatureActive {
                    Stage0Diagnostics.log(
                        "clipboard_legacy_request ignored: clipboard module off"
                    )
                    return
                }
                await NotificationCoordinator.postBackgroundNotification(
                    nonce: sequence,
                    clipboardSync: clipboardRequest,
                    receivedAt: receivedAt,
                    appState: state
                )
            }
        }
        bluetooth.onHeartbeat = {
            // 日程 18084 的后台恢复走"不走主线程"的 detached 任务：后台被唤醒时
            // 主线程队列可能拿不到调度，等 MainActor 会把恢复拖到超时（华为侧
            // 表现为 operation timeout）。这里直接让心跳（bleQueue）唤起恢复。
            // 先判断当前功能是不是日程：featureEnabled 是非隔离状态，无需主线程。
            if CalendarBridgeServer.shared.featureEnabled {
                Task.detached(priority: .userInitiated) {
                    await CalendarBridgeServer.shared.heartbeatRecover()
                }
            }
            Task { @MainActor in
                ModuleManager.shared.handleBLEHeartbeat()
            }
        }
        bluetooth.onClipboardSyncRequest = { nonce, receivedAt in
            let state = Stage0Diagnostics.applicationState()
            Task { @MainActor in
                guard ModuleManager.shared.clipboardFeatureActive else {
                    Stage0Diagnostics.log(
                        "clipboard_sync_request ignored: clipboard module off"
                    )
                    return
                }
                await NotificationCoordinator.postBackgroundNotification(
                    nonce: nonce,
                    clipboardSync: true,
                    receivedAt: receivedAt,
                    appState: state
                )
            }
        }
        bluetooth.onHuaweiContentPush = { eventId, title, body, targetURL in
            let state = Stage0Diagnostics.applicationState()
            NotificationCoordinator.postContentNotificationNow(
                eventId: eventId,
                title: title,
                body: body,
                targetURL: targetURL,
                receivedAt: Date(),
                appState: state
            )
        }
        // 华为日程命令（0x40）：CoreBluetooth 写入会把后台进程唤醒执行此回调。
        // 不依赖 18084 HTTP 服务开关，保证后台也能写入 EventKit。
        bluetooth.onCalendarCommand = { frame in
            Task { @MainActor in
                await CalendarBleCommandHandler.shared.handle(frame)
            }
        }
        bluetooth.start()
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            Stage0Diagnostics.log(
                "notification_authorization status=\(settings.authorizationStatus.rawValue)"
            )
        }
        InboxRouter.ensureInbox()
        InboxRouter.drainSystemInbox()
        wireBLEChangeSenders()
        // Ask the system for a token even if the user has not opened the BLE page.
        // Without the Push Notifications capability this reports a failure instead
        // of a token, and nothing is registered with the relay.
        UIApplication.shared.registerForRemoteNotifications()
        return true
    }

    /// Gallery/files change events are metadata only. The actual thumbnails
    /// and file bytes stay on 18080/18083 and are fetched on demand.
    private func wireBLEChangeSenders() {
        let send: (Data) -> Void = { data in
            guard let json = String(data: data, encoding: .utf8) else { return }
            XingheBLE.shared.notifyControlEvent(json)
        }
        GalleryServer.shared.bleEventSender = send
        FileChangeMonitor.shared.bleEventSender = send
    }

    func applicationWillResignActive(_ application: UIApplication) {
        Stage0Diagnostics.log(
            "app_will_resign_active process=\(Stage0Diagnostics.processId)"
        )
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        Stage0Diagnostics.log(
            "app_background process=\(Stage0Diagnostics.processId)"
        )
        ModuleManager.shared.appDidEnterBackground()
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        Stage0Diagnostics.log(
            "app_will_enter_foreground process=\(Stage0Diagnostics.processId)"
        )
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Stage0Diagnostics.log(
            "app_active process=\(Stage0Diagnostics.processId)"
        )
        ModuleManager.shared.appWillEnterForeground()
    }

    /// 其他 App「用星河桥打开」或分享面板「拷贝到星河桥」时走这里。
    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        InboxRouter.handle(urls: [url], moveOriginals: false)
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushRegistration.register(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        PushRegistration.reportFailure(error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        NotificationCoordinator.shared.handleRemotePayload(userInfo)
        completionHandler(.newData)
    }
}
