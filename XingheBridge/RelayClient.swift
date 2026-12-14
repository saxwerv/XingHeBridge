import Foundation
import Combine

@MainActor
final class RelayClient: ObservableObject {
    @Published private(set) var status: String = "未连接"
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var transport: String = "—"
    @Published private(set) var lastError: String = ""
    @Published private(set) var lastEvent: BridgeEvent?
    @Published private(set) var lastEventAt: Date?
    @Published private(set) var eventsReceived: Int = 0

    private let session: URLSession
    private var config: RelayConfig?
    private var wsTask: URLSessionWebSocketTask?
    private var wsLoop: Task<Void, Never>?
    private var pollLoop: Task<Void, Never>?
    private var webSocketReady = false
    private var httpHealthy = false
    private var foreground = true
    private var seenEventIds: [String] = []
    private var runToken = 0

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 90
        configuration.waitsForConnectivity = true
        session = URLSession(configuration: configuration)
    }

    func start(settings: AppSettings) {
        guard let newConfig = RelayConfig(settings: settings) else {
            status = "配置不完整"
            isConnected = false
            lastError = "请填写 relay 地址、token 和 deviceId；relay 地址必须是 http(s) URL。"
            return
        }

        cancelLoops()
        config = newConfig
        foreground = true
        status = "正在连接…"
        lastError = ""
        startWebSocketLoop(newConfig)
        startPolling(newConfig)
    }

    func stop() {
        cancelLoops()
        config = nil
        status = "已停止"
        isConnected = false
        transport = "—"
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        guard let currentConfig = config else { return }

        if value {
            status = "正在恢复连接…"
            startWebSocketLoop(currentConfig)
            startPolling(currentConfig)
        } else {
            cancelLoops(keepConfig: true)
            status = "后台已暂停本地连接"
            transport = "暂停"
            isConnected = false
            lastError = "iOS 挂起 App 后，WebSocket/HTTP 长轮询不能稳定保持。真实后台送达请接 APNs；本地 Demo 在前台运行。"
        }
    }

    func sendTestNotification(settings: AppSettings, targetURL: String) async throws -> String {
        guard let relayConfig = RelayConfig(settings: settings) else {
            throw RelayClientError.invalidConfiguration("请先填写并保存 relay 地址、token 和 deviceId。")
        }
        guard let url = relayConfig.notifyURL else {
            throw RelayClientError.invalidConfiguration("notify URL 无效。")
        }
        let trimmedTarget = targetURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isAllowedTargetURL(trimmedTarget) else {
            throw RelayClientError.invalidConfiguration("targetURL 必须是带 scheme 的绝对 URL，且不能是 javascript/file/data。")
        }

        let payload = NotifyPayload(
            deviceId: relayConfig.deviceId,
            title: "星河桥 · 本机测试",
            body: "这条通知由 iOS bridge 主动经 relay 发送。",
            targetURL: trimmedTarget,
            eventId: "ios-test-\(Int(Date().timeIntervalSince1970))-\(Int.random(in: 1000...9999))"
        )
        let response = try await sendNotify(url: url, config: relayConfig, payload: payload)
        let mode = response.delivery?.mode ?? "unknown"
        if response.duplicate == true {
            return "relay 认为 eventId 重复，未再次投递。"
        }
        if response.delivery?.queued == true {
            return "relay 已排队（\(mode)），但 bridge 尚未在线接收；这不等于通知已显示。"
        }
        return "relay 已交给在线 bridge（\(mode)）。bridge 收到后会尝试排程本地通知。"
    }

    static func isAllowedTargetURL(_ value: String) -> Bool {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else {
            return false
        }
        return !["javascript", "file", "data"].contains(scheme)
    }

    private func startWebSocketLoop(_ relayConfig: RelayConfig) {
        guard wsLoop == nil else { return }
        let token = runToken
        wsLoop = Task { [weak self] in
            var retrySeconds: UInt64 = 1
            while !Task.isCancelled {
                guard let self,
                      self.runToken == token,
                      self.foreground,
                      self.config == relayConfig else {
                    break
                }
                do {
                    try await self.runWebSocket(relayConfig, token: token)
                    retrySeconds = 1
                } catch {
                    if !Task.isCancelled && self.runToken == token {
                        self.webSocketReady = false
                        self.lastError = "WebSocket：\(error.localizedDescription)"
                        self.updateStatus()
                    }
                }
                guard !Task.isCancelled else { break }
                try? await Task.sleep(nanoseconds: retrySeconds * 1_000_000_000)
                retrySeconds = min(retrySeconds * 2, 15)
            }
        }
    }

    private func runWebSocket(_ relayConfig: RelayConfig, token: Int) async throws {
        guard let url = relayConfig.webSocketURL else {
            throw RelayClientError.invalidConfiguration("WebSocket URL 无效。")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Bearer \(relayConfig.token)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        wsTask = task
        task.resume()
        defer {
            if wsTask === task {
                wsTask = nil
            }
            task.cancel(with: .goingAway, reason: nil)
            if runToken == token {
                webSocketReady = false
                updateStatus()
            }
        }

        while !Task.isCancelled {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                handleWebSocketText(text, token: token)
            case .data(let data):
                if let text = String(data: data, encoding: .utf8) {
                    handleWebSocketText(text, token: token)
                }
            @unknown default:
                break
            }
        }
    }

    private func handleWebSocketText(_ text: String, token: Int) {
        guard runToken == token else { return }
        guard let data = text.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(RelayEnvelope.self, from: data) else {
            return
        }
        switch envelope.type {
        case "ready":
            webSocketReady = true
            lastError = ""
            updateStatus()
        case "event":
            if let event = envelope.event {
                receive(event, via: "WebSocket", token: token)
            }
        default:
            break
        }
    }

    private func startPolling(_ relayConfig: RelayConfig) {
        guard pollLoop == nil else { return }
        let token = runToken
        pollLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.runToken == token,
                      self.foreground,
                      self.config == relayConfig else {
                    break
                }
                do {
                    let event = try await self.pollOnce(relayConfig)
                    guard self.runToken == token else { break }
                    self.httpHealthy = true
                    self.updateStatus()
                    if let event {
                        self.receive(event, via: "HTTP 长轮询", token: token)
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    if Task.isCancelled || self.runToken != token { break }
                    self.httpHealthy = false
                    self.lastError = "HTTP 长轮询：\(error.localizedDescription)"
                    self.updateStatus()
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    private func pollOnce(_ relayConfig: RelayConfig) async throws -> BridgeEvent? {
        guard let url = relayConfig.eventsURL else {
            throw RelayClientError.invalidConfiguration("/events URL 无效。")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 35
        request.setValue("Bearer \(relayConfig.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RelayClientError.invalidResponse("relay 没有返回 HTTP 响应。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayClientError.http(
                status: http.statusCode,
                message: Self.serverMessage(from: data)
            )
        }
        guard let decoded = try? JSONDecoder().decode(EventsResponse.self, from: data) else {
            throw RelayClientError.invalidResponse("无法解析 /events 响应。")
        }
        guard decoded.ok else {
            throw RelayClientError.rejected(decoded.error ?? "relay 拒绝了 /events 请求。")
        }
        return decoded.event
    }

    private func receive(_ event: BridgeEvent, via: String, token: Int) {
        guard runToken == token else { return }
        guard !seenEventIds.contains(event.eventId) else { return }
        seenEventIds.append(event.eventId)
        if seenEventIds.count > 100 {
            seenEventIds.removeFirst(seenEventIds.count - 100)
        }

        lastEvent = event
        lastEventAt = Date()
        eventsReceived += 1
        transport = via
        isConnected = true
        lastError = ""
        updateStatus()
        Task {
            await NotificationCoordinator.shared.schedule(event)
        }
    }

    private func updateStatus() {
        guard foreground else { return }
        if webSocketReady {
            status = "在线（WebSocket）"
            transport = "WebSocket"
            isConnected = true
        } else if httpHealthy {
            status = "在线（HTTP 长轮询）"
            transport = "HTTP 长轮询"
            isConnected = true
        } else {
            status = "等待 relay…"
            isConnected = false
        }
    }

    private func cancelLoops(keepConfig: Bool = false) {
        runToken += 1
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsLoop?.cancel()
        wsLoop = nil
        pollLoop?.cancel()
        pollLoop = nil
        webSocketReady = false
        httpHealthy = false
        if !keepConfig {
            config = nil
        }
    }

    private func sendNotify(
        url: URL,
        config relayConfig: RelayConfig,
        payload: NotifyPayload
    ) async throws -> NotifyResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(relayConfig.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RelayClientError.invalidResponse("relay 没有返回 HTTP 响应。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayClientError.http(
                status: http.statusCode,
                message: Self.serverMessage(from: data)
            )
        }
        guard let decoded = try? JSONDecoder().decode(NotifyResponse.self, from: data) else {
            throw RelayClientError.invalidResponse("无法解析 /notify 响应。")
        }
        guard decoded.ok else {
            throw RelayClientError.rejected(decoded.error ?? "relay 拒绝了 /notify 请求。")
        }
        return decoded
    }

    private static func serverMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dictionary = object as? [String: Any],
           let error = dictionary["error"] as? String {
            return error
        }
        let raw = String(data: data, encoding: .utf8) ?? "未知错误"
        return String(raw.prefix(300))
    }
}
