import Foundation
import Combine

/// Development-only settings. The relay token is stored in UserDefaults for
/// demo convenience; production should move credentials to Keychain.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private enum Key {
        static let relayBaseURL = ContinuitySettingsKey.relayBaseURL
        static let relayToken = ContinuitySettingsKey.relayToken
        static let directBaseURL = ContinuitySettingsKey.directBaseURL
        static let directToken = ContinuitySettingsKey.directToken
        static let deviceId = ContinuitySettingsKey.deviceId
        static let clipboardTargetDeviceId = "clipboardTargetDeviceId"
        static let continuityTargetDeviceId = ContinuitySettingsKey.targetDeviceId
        static let testTargetURL = "testTargetURL"
    }

    private let defaults: UserDefaults
    private var sharedDefaultsObserver: NSObjectProtocol?

    @Published var relayBaseURL: String {
        didSet { persist(relayBaseURL, forKey: Key.relayBaseURL) }
    }

    @Published var token: String {
        didSet { persist(token, forKey: Key.relayToken) }
    }

    @Published var directBaseURL: String {
        didSet { persist(directBaseURL, forKey: Key.directBaseURL) }
    }

    @Published var directToken: String {
        didSet { persist(directToken, forKey: Key.directToken) }
    }

    @Published var deviceId: String {
        didSet { persist(deviceId, forKey: Key.deviceId) }
    }

    @Published var clipboardTargetDeviceId: String {
        didSet {
            persist(clipboardTargetDeviceId, forKey: Key.clipboardTargetDeviceId)
        }
    }

    @Published var continuityTargetDeviceId: String {
        didSet {
            persist(continuityTargetDeviceId, forKey: Key.continuityTargetDeviceId)
        }
    }

    @Published var testTargetURL: String {
        didSet { persist(testTargetURL, forKey: Key.testTargetURL) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let shared = ContinuityShared.sharedDefaults
        relayBaseURL = AppSettings.preferredString(
            key: Key.relayBaseURL,
            shared: shared,
            standard: defaults,
            fallback: "http://192.168.1.100:8788"
        )
        token = AppSettings.preferredString(
            key: Key.relayToken,
            shared: shared,
            standard: defaults,
            fallback: ""
        )
        directBaseURL = AppSettings.preferredString(
            key: Key.directBaseURL,
            shared: shared,
            standard: defaults,
            fallback: "http://192.168.43.1:18081"
        )
        directToken = AppSettings.preferredString(
            key: Key.directToken,
            shared: shared,
            standard: defaults,
            fallback: "xhbr2026"
        )
        deviceId = AppSettings.preferredString(
            key: Key.deviceId,
            shared: shared,
            standard: defaults,
            fallback: "iphone-demo"
        )
        clipboardTargetDeviceId = AppSettings.preferredString(
            key: Key.clipboardTargetDeviceId,
            shared: shared,
            standard: defaults,
            fallback: "huawei-demo"
        )
        continuityTargetDeviceId = AppSettings.preferredString(
            key: Key.continuityTargetDeviceId,
            shared: shared,
            standard: defaults,
            fallback: "huawei-demo"
        )
        testTargetURL = AppSettings.preferredString(
            key: Key.testTargetURL,
            shared: shared,
            standard: defaults,
            fallback: "xinghebridge://open"
        )
        migrateSharedSettings()
        sharedDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reloadSharedEndpoint()
        }
    }

    deinit {
        if let sharedDefaultsObserver {
            NotificationCenter.default.removeObserver(sharedDefaultsObserver)
        }
    }

    var normalizedBaseURL: String {
        var value = relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    var isConfigured: Bool {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let components = URLComponents(string: normalizedBaseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            return false
        }
        return true
    }

    var sharedGroupAvailable: Bool {
        ContinuityShared.hasAppGroup
    }

    func endpointURL(path: String, queryItems: [URLQueryItem] = []) -> URL? {
        RelayEndpoint.url(baseURL: normalizedBaseURL, path: path, queryItems: queryItems)
    }

    private func persist(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
        ContinuityShared.sharedDefaults?.set(value, forKey: key)
    }

    private func reloadSharedEndpoint() {
        let shared = ContinuityShared.settingsDefaults
        let direct = shared.string(forKey: Key.directBaseURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let directToken = shared.string(forKey: Key.directToken)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !direct.isEmpty, direct != directBaseURL {
            directBaseURL = direct
        }
        if !directToken.isEmpty, directToken != self.directToken {
            self.directToken = directToken
        }
    }

    private static func preferredString(
        key: String,
        shared: UserDefaults?,
        standard: UserDefaults,
        fallback: String
    ) -> String {
        if let value = shared?.string(forKey: key),
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        if let value = standard.string(forKey: key),
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        return fallback
    }

    /// Existing installs keep their settings in `.standard`; copy them into the
    /// App Group once so the share extension sees the same relay and device ids.
    private func migrateSharedSettings() {
        guard let shared = ContinuityShared.sharedDefaults else { return }
        let values: [(String, String)] = [
            (Key.relayBaseURL, relayBaseURL),
            (Key.relayToken, token),
            (Key.directBaseURL, directBaseURL),
            (Key.directToken, directToken),
            (Key.deviceId, deviceId),
            (Key.clipboardTargetDeviceId, clipboardTargetDeviceId),
            (Key.continuityTargetDeviceId, continuityTargetDeviceId),
            (Key.testTargetURL, testTargetURL),
        ]
        for (key, value) in values where shared.string(forKey: key) == nil {
            shared.set(value, forKey: key)
        }
    }
}

enum RelayEndpoint {
    static func url(
        baseURL: String,
        path: String,
        queryItems: [URLQueryItem] = []
    ) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        components.path = basePath + path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.url
    }

    static func webSocketURL(baseURL: String, deviceId: String) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
        switch components.scheme?.lowercased() {
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        default:
            return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        components.path = basePath + "/bridge"
        components.queryItems = [URLQueryItem(name: "deviceId", value: deviceId)]
        return components.url
    }
}
