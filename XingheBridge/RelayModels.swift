import Foundation

struct BridgeEvent: Codable, Identifiable, Equatable {
    let eventId: String
    let title: String
    let body: String
    let targetURL: String
    let deviceId: String?
    let createdAt: Double?

    var id: String { eventId }
}

struct RelayEnvelope: Codable {
    let type: String
    let event: BridgeEvent?
    let deviceId: String?
    let queued: Int?
}

struct DeliveryInfo: Codable {
    let mode: String?
    let bridgeOnline: Bool?
    let queued: Bool?
}

struct NotifyResponse: Codable {
    let ok: Bool
    let eventId: String?
    let delivery: DeliveryInfo?
    let duplicate: Bool?
    let note: String?
    let error: String?
}

struct EventsResponse: Codable {
    let ok: Bool
    let event: BridgeEvent?
    let error: String?
}

struct RegisterPushResponse: Codable {
    let ok: Bool
    let apns: String?
    let note: String?
    let error: String?
}

struct NotifyPayload: Codable {
    let deviceId: String
    let title: String
    let body: String
    let targetURL: String
    let eventId: String
}

struct PushRegisterPayload: Codable {
    let deviceId: String
    let token: String
    let environment: String
}

enum RelayClientError: LocalizedError {
    case invalidConfiguration(String)
    case invalidResponse(String)
    case http(status: Int, message: String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return message
        case .invalidResponse(let message):
            return message
        case .http(let status, let message):
            return "HTTP \(status)：\(message)"
        case .rejected(let message):
            return message
        }
    }
}

struct RelayConfig: Equatable {
    let baseURL: String
    let token: String
    let deviceId: String

    init?(settings: AppSettings) {
        guard settings.isConfigured else { return nil }
        baseURL = settings.normalizedBaseURL
        token = settings.token.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceId = settings.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var eventsURL: URL? {
        RelayEndpoint.url(
            baseURL: baseURL,
            path: "/events",
            queryItems: [
                URLQueryItem(name: "deviceId", value: deviceId),
                URLQueryItem(name: "wait", value: "20")
            ]
        )
    }

    var notifyURL: URL? {
        RelayEndpoint.url(baseURL: baseURL, path: "/notify")
    }

    var registerPushURL: URL? {
        RelayEndpoint.url(baseURL: baseURL, path: "/register-push")
    }

    var webSocketURL: URL? {
        RelayEndpoint.webSocketURL(baseURL: baseURL, deviceId: deviceId)
    }
}
