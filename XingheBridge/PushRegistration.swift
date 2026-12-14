import Foundation
import UIKit

/// APNs extension point only. This file registers a device token with the
/// demo relay. It deliberately contains no key, certificate or team ID.
enum PushRegistration {
    static func register(deviceToken: Data) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            NotificationCoordinator.shared.setPushToken(hexToken)
            await sendToRelay(hexToken: hexToken)
        }
    }

    static func reportFailure(_ error: Error) {
        Task { @MainActor in
            NotificationCoordinator.shared.setPushStatus(
                "APNs 注册失败：\(error.localizedDescription)"
            )
        }
    }

    @MainActor
    private static func sendToRelay(hexToken: String) async {
        let settings = AppSettings.shared
        guard let config = RelayConfig(settings: settings),
              let url = config.registerPushURL else {
            NotificationCoordinator.shared.setPushStatus(
                "已拿到 APNs token，但 relay 配置不完整，未上报。"
            )
            return
        }

        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(
            PushRegisterPayload(
                deviceId: config.deviceId,
                token: hexToken,
                environment: environment
            )
        )

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                NotificationCoordinator.shared.setPushStatus(
                    "APNs token 上报失败：HTTP \(status)"
                )
                return
            }
            let decoded = try? JSONDecoder().decode(RegisterPushResponse.self, from: data)
            if decoded?.ok == true {
                NotificationCoordinator.shared.setPushStatus(
                    "APNs token 已上报；relay 状态=\(decoded?.apns ?? "unknown")。"
                    + "服务器尚未配置发送凭证，因此不会真的发推送。"
                )
            } else {
                NotificationCoordinator.shared.setPushStatus(
                    "APNs token 上报被拒绝：\(decoded?.error ?? "未知错误")"
                )
            }
        } catch {
            NotificationCoordinator.shared.setPushStatus(
                "APNs token 上报失败：\(error.localizedDescription)"
            )
        }
    }
}
