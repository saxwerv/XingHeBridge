import AppIntents
import Foundation
import SwiftUI

@main
@MainActor
struct XingheBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = AppSettings.shared
    @StateObject private var relay = RelayClient()
    @StateObject private var notifications = NotificationCoordinator.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(relay)
                .environmentObject(notifications)
                .onOpenURL { url in
                    if url.isFileURL {
                        InboxRouter.handle(urls: [url])
                    } else {
                        URLRouter.shared.handle(url)
                    }
                }
        }
    }
}

// MARK: - Siri / Shortcuts bridge

private struct HuaweiAgentConfig {
    let baseURL: String
    let token: String
    let sourceDeviceId: String
    let targetDeviceId: String

    static func load(defaults: UserDefaults = .standard) -> HuaweiAgentConfig? {
        let baseURL = (defaults.string(forKey: ContinuitySettingsKey.relayBaseURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let token = (defaults.string(forKey: ContinuitySettingsKey.relayToken) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceDeviceId = (defaults.string(forKey: ContinuitySettingsKey.deviceId) ?? "iphone-demo")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDeviceId = (defaults.string(forKey: ContinuitySettingsKey.targetDeviceId) ?? "huawei-demo")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURL.isEmpty, !token.isEmpty, !sourceDeviceId.isEmpty, !targetDeviceId.isEmpty,
              let components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            return nil
        }
        return HuaweiAgentConfig(
            baseURL: baseURL,
            token: token,
            sourceDeviceId: sourceDeviceId,
            targetDeviceId: targetDeviceId
        )
    }
}

private enum HuaweiAgentError: LocalizedError {
    case notConfigured
    case featureDisabled
    case invalidURL
    case invalidResponse
    case http(Int, String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先在星河桥设置里填写 relay 地址、Token 和华为 Device ID。"
        case .featureDisabled:
            return "请先在星河桥控制中心开启 Siri 指令。"
        case .invalidURL:
            return "relay 地址无效。"
        case .invalidResponse:
            return "relay 返回了无法解析的结果。"
        case .http(let status, let message):
            return "relay HTTP \(status)：\(message)"
        case .failed(let message):
            return message
        }
    }
}

private struct HuaweiAgentClient {
    struct CommandResult {
        let status: String
        let detail: String
    }

    static func send(
        action: String,
        params: [String: String],
        waitSeconds: Int = 12
    ) async throws -> CommandResult {
        guard AgentFeatureFlag.isEnabled else {
            throw HuaweiAgentError.featureDisabled
        }
        guard let config = HuaweiAgentConfig.load() else {
            throw HuaweiAgentError.notConfigured
        }
        guard let url = RelayEndpoint.url(
            baseURL: config.baseURL,
            path: "/agent/command",
            queryItems: [URLQueryItem(name: "wait", value: String(waitSeconds))]
        ) else {
            throw HuaweiAgentError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(waitSeconds + 5)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let payload: [String: Any] = [
            "taskId": UUID().uuidString,
            "sourceDeviceId": config.sourceDeviceId,
            "targetDeviceId": config.targetDeviceId,
            "action": action,
            "params": params,
            "nonce": UUID().uuidString,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HuaweiAgentError.invalidResponse
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let message = (object?["error"] as? String) ?? String(data: data, encoding: .utf8) ?? "未知错误"
            throw HuaweiAgentError.http(http.statusCode, String(message.prefix(300)))
        }
        guard let object = object else {
            throw HuaweiAgentError.invalidResponse
        }
        let status = (object["status"] as? String) ?? "dispatched"
        let result = object["result"] as? [String: Any]
        let detail = (result?["detail"] as? String)
            ?? (object["note"] as? String)
            ?? ""
        return CommandResult(status: status, detail: detail)
    }
}

struct FindHuaweiIntent: AppIntent {
    static var title: LocalizedStringResource = "找华为"
    static var description = IntentDescription("让已配对的华为手机响铃并振动。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(action: "ring", params: [:])
            if result.status == "success" {
                return .result(dialog: "已让华为响铃。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct NavigateHomeIntent: AppIntent {
    static var title: LocalizedStringResource = "华为导航回家"
    static var description = IntentDescription("在华为手机上打开地图并搜索“家”。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(
                action: "navigate",
                params: ["destination": "家"]
            )
            if result.status == "success" {
                return .result(dialog: "已在华为打开回家的地图。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct NavigateHuaweiIntent: AppIntent {
    static var title: LocalizedStringResource = "华为打开地图"
    static var description = IntentDescription("在华为手机上搜索一个目的地。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "目的地", description: "例如：天安门、公司、家")
    var destination: String

    init() {}

    init(destination: String) {
        self.destination = destination
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(
                action: "navigate",
                params: ["destination": destination]
            )
            if result.status == "success" {
                return .result(dialog: "已在华为打开 \(destination) 的地图。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

struct SetHuaweiClipboardIntent: AppIntent {
    static var title: LocalizedStringResource = "发文字到华为"
    static var description = IntentDescription("把一段文字写入华为手机的系统剪贴板。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "文本")
    var text: String

    init() {}

    init(text: String) {
        self.text = text
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let result = try await HuaweiAgentClient.send(
                action: "clipboard.set",
                params: ["text": text]
            )
            if result.status == "success" {
                return .result(dialog: "已写入华为剪贴板。")
            }
            return .result(dialog: "指令已发给华为，当前状态：\(result.status)。")
        } catch {
            return .result(dialog: "没发出去：\(error.localizedDescription)")
        }
    }
}

@available(iOS 16.4, *)
struct XingheAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: FindHuaweiIntent(),
            phrases: [
                "用\(.applicationName)找我的华为",
            ],
            shortTitle: "找华为",
            systemImageName: "iphone.radiowaves.left.and.right"
        )
        AppShortcut(
            intent: NavigateHomeIntent(),
            phrases: [
                "用\(.applicationName)让华为导航回家",
            ],
            shortTitle: "华为回家",
            systemImageName: "map"
        )
        AppShortcut(
            intent: NavigateHuaweiIntent(),
            phrases: [
                "用\(.applicationName)在华为打开地图",
            ],
            shortTitle: "华为地图",
            systemImageName: "map"
        )
        AppShortcut(
            intent: SetHuaweiClipboardIntent(),
            phrases: [
                "用\(.applicationName)把文字发到华为",
            ],
            shortTitle: "发到华为",
            systemImageName: "doc.on.clipboard"
        )
    }
}
