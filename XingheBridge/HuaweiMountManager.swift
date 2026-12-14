import Foundation
import FileProvider
import os

/// 把华为端的文件服务挂成「文件」App 里的一个位置。
///
/// 真正的读写逻辑在 `XingheFileProvider` 扩展里；这里只负责域（domain）的
/// 注册/移除，以及把华为端地址写进两边共享的 App Group。
final class HuaweiMountManager {
    static let shared = HuaweiMountManager()

    /// 签名用的 profile 已经带了这个 App Group，扩展和主 App 都用它。
    static let appGroup = "group.nz.zheha.poki.33M6VVVWZ5"
    static let domainIdentifier = "com.example.xinghebridge.huawei"
    static let addressPlaceholder = "http://<华为 IP>:18085"
    static let defaultFilesPort = 18085
    static let defaultToken = "xhbr2026"
    static let endpointDidChange = Notification.Name(
        "com.example.xinghebridge.huawei.filesEndpointChanged"
    )

    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "Mount")

    private var defaults: UserDefaults {
        UserDefaults(suiteName: Self.appGroup) ?? .standard
    }

    var baseURL: String {
        get {
            let raw = Self.normalizedBaseURL(
                defaults.string(forKey: "huaweiFileBaseURL") ?? ""
            )
            if raw.contains(":18082") {
                let migrated = raw.replacingOccurrences(
                    of: ":18082",
                    with: ":18085"
                )
                defaults.set(migrated, forKey: "huaweiFileBaseURL")
                return migrated
            }
            return raw
        }
        set {
            let normalized = Self.normalizedBaseURL(newValue)
            if normalized.isEmpty {
                defaults.removeObject(forKey: "huaweiFileBaseURL")
            } else {
                defaults.set(normalized, forKey: "huaweiFileBaseURL")
            }
        }
    }

    var rootID: String {
        get { defaults.string(forKey: "huaweiFileRoot") ?? "shared" }
        set { defaults.set(newValue, forKey: "huaweiFileRoot") }
    }

    var token: String {
        get {
            let stored = (defaults.string(forKey: "huaweiFileToken") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stored.isEmpty { return stored }
            let direct = (ContinuityShared.settingsDefaults.string(
                forKey: ContinuitySettingsKey.directToken
            ) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return direct.isEmpty ? Self.defaultToken : direct
        }
        set { defaults.set(newValue, forKey: "huaweiFileToken") }
    }

    private var domain: NSFileProviderDomain {
        NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: Self.domainIdentifier),
            displayName: "华为手机"
        )
    }

    // MARK: 状态

    func refresh(_ completion: @escaping (String) -> Void) {
        let targetURL = baseURL
        let targetToken = token
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
            let mounted = domains.contains { $0.identifier.rawValue == Self.domainIdentifier }
            let total = domains.count
            if let error = error {
                DispatchQueue.main.async {
                    completion("读取失败：\(error.localizedDescription)")
                }
                return
            }
            guard mounted else {
                DispatchQueue.main.async {
                    completion("未挂载 · 点下面按钮把华为手机加进文件 App")
                }
                return
            }
            Task {
                let health = await self.probeFilesServer(
                    baseURL: targetURL,
                    token: targetToken
                )
                DispatchQueue.main.async {
                    if health.ok {
                        completion("已挂载 · 文件 App 左侧「华为手机」（共 \(total) 个位置）")
                    } else {
                        completion("已注册但华为 18085 未响应 · \(health.detail)")
                    }
                }
            }
        }
    }

    // MARK: 挂载

    /// BLE publishes the Huawei file port separately from continuity/clipboard.
    /// Store it in the App Group value read by both the app and the extension.
    func updateEndpoint(host: String, filesPort: Int, token tokenValue: String) {
        guard let endpoint = Self.endpointBaseURL(host: host, port: filesPort) else {
            logger.error("[XHBR-MOUNT] endpoint rejected host=\(host, privacy: .public)")
            return
        }
        let cleanToken = tokenValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            logger.error("[XHBR-MOUNT] endpoint rejected empty token")
            return
        }
        let previousURL = baseURL
        let previousToken = token
        baseURL = endpoint
        token = cleanToken
        guard previousURL != endpoint || previousToken != cleanToken else { return }
        logger.notice("[XHBR-MOUNT] endpoint updated \(endpoint, privacy: .public)")
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Self.endpointDidChange,
                object: self
            )
        }
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
            guard error == nil,
                  domains.contains(where: {
                      $0.identifier.rawValue == Self.domainIdentifier
                  }) else {
                return
            }
            DispatchQueue.main.async {
                self.signalRefresh()
                self.probe(autoReRegister: true)
            }
        }
    }

    func mount(baseURL: String, completion: @escaping (Bool, String) -> Void) {
        let targetURL = Self.normalizedBaseURL(baseURL)
        guard !targetURL.isEmpty else {
            completion(false, "请先填写华为 18085 文件服务地址")
            return
        }
        let targetToken = token
        Task {
            let health = await self.probeFilesServer(
                baseURL: targetURL,
                token: targetToken
            )
            guard health.ok else {
                DispatchQueue.main.async {
                    completion(false, "华为 18085 未响应 · \(health.detail)")
                }
                return
            }
            self.baseURL = targetURL
            self.defaults.set(true, forKey: "huaweiMountEnabled")
            self.defaults.set(false, forKey: "huaweiMountOptOut")
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, domainsError in
                if let domainsError = domainsError {
                    self.defaults.set(false, forKey: "huaweiMountEnabled")
                    DispatchQueue.main.async {
                        completion(false, "读取挂载状态失败：\(domainsError.localizedDescription)")
                    }
                    return
                }
                if domains.contains(where: {
                    $0.identifier.rawValue == Self.domainIdentifier
                }) {
                    DispatchQueue.main.async {
                        self.signalRefresh()
                        self.probe(autoReRegister: true)
                        completion(true, "已挂载，打开「文件」App → 浏览 → 华为手机")
                    }
                    return
                }
                NSFileProviderManager.add(self.domain) { error in
                    DispatchQueue.main.async {
                        if let error = error {
                            self.defaults.set(false, forKey: "huaweiMountEnabled")
                            self.logger.error("[XHBR-MOUNT] add failed \(String(describing: error), privacy: .public)")
                            completion(false, "挂载失败：\(error.localizedDescription)")
                            return
                        }
                        self.logger.notice("[XHBR-MOUNT] domain added")
                        completion(true, "已挂载，打开「文件」App → 浏览 → 华为手机")
                    }
                }
            }
        }
    }

    func unmount(completion: @escaping (Bool, String) -> Void) {
        defaults.set(true, forKey: "huaweiMountOptOut")
        let target = domain
        NSFileProviderManager.remove(target) { error in
            DispatchQueue.main.async {
                if let error = error {
                    completion(false, "卸载失败：\(error.localizedDescription)")
                    return
                }
                completion(true, "已从「文件」App 移除华为手机")
            }
        }
    }

    /// 通知扩展「后端地址变了」，让它丢弃缓存重新列一次。
    func signalRefresh() {
        let target = domain
        guard let manager = NSFileProviderManager(for: target) else { return }
        manager.signalEnumerator(for: .rootContainer) { _ in }
        manager.signalEnumerator(for: .workingSet) { _ in }
    }

    // MARK: 启动时自愈

    /// 允许在「星河共享」里放一个 `.huawei-fs-base` 文本文件覆盖地址，
    /// 免去在手机上手动输入（也方便脚本化联调）。
    func applyOverrideFileIfPresent() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let file = documents
            .appendingPathComponent("星河共享", isDirectory: true)
            .appendingPathComponent(".huawei-fs-base")
        let shared = documents.appendingPathComponent("星河共享", isDirectory: true)
        // 脚本化开关：在「星河共享」里放标记文件即可，不用点屏幕。
        if FileManager.default.fileExists(atPath: shared.appendingPathComponent(".huawei-mount").path) {
            defaults.set(true, forKey: "huaweiMountEnabled")
            defaults.set(false, forKey: "huaweiMountOptOut")
            logger.notice("[XHBR-MOUNT] mount marker found")
        }
        if FileManager.default.fileExists(atPath: shared.appendingPathComponent(".huawei-unmount").path) {
            defaults.set(true, forKey: "huaweiMountOptOut")
            logger.notice("[XHBR-MOUNT] unmount marker found")
        }
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        baseURL = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        logger.notice("[XHBR-MOUNT] base override \(trimmed, privacy: .public)")
    }

    /// App 启动时把域补上：用户卸载过一次就不再自动加回来。
    func ensureMountedIfNeeded() {
        applyOverrideFileIfPresent()
        let store = defaults
        // 默认不自动注册域：扩展还没在 iOS 27 上跑通之前，不在「文件」App 里
        // 留一个点进去就报错的位置。用户主动点「挂载」再打开这个开关。
        guard store.bool(forKey: "huaweiMountEnabled") else { return }
        if store.bool(forKey: "huaweiMountOptOut") { return }
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            if domains.contains(where: { $0.identifier.rawValue == Self.domainIdentifier }) {
                self.logger.notice("[XHBR-MOUNT] already mounted")
                self.probe(autoReRegister: true)
                return
            }
            self.mount(baseURL: self.baseURL) { ok, text in
                self.logger.notice("[XHBR-MOUNT] auto mount ok=\(ok, privacy: .public) \(text, privacy: .public)")
                if ok { self.probe(autoReRegister: true) }
            }
        }
    }

    /// 让系统去问扩展要根目录的可见地址；扩展能不能跑通，看这条日志。
    func probe(autoReRegister: Bool = false) {
        let targetURL = baseURL
        let targetToken = token
        Task {
            let health = await self.probeFilesServer(
                baseURL: targetURL,
                token: targetToken
            )
            guard health.ok else {
                self.logger.notice(
                    "[XHBR-MOUNT] probe skipped: \(health.detail, privacy: .public)"
                )
                return
            }
            DispatchQueue.main.async {
                self.probeExtension(autoReRegister: autoReRegister)
            }
        }
    }

    private func probeExtension(autoReRegister: Bool) {
        let target = domain
        guard let manager = NSFileProviderManager(for: target) else {
            logger.error("[XHBR-MOUNT] probe no manager")
            return
        }
        manager.getUserVisibleURL(for: .rootContainer) { url, error in
            if let error = error {
                self.logger.error("[XHBR-MOUNT] probe failed \(String(describing: error), privacy: .public)")
                if autoReRegister {
                    self.logger.notice("[XHBR-MOUNT] re-registering domain")
                    self.reRegister(attempt: 1)
                }
            } else {
                self.logger.notice("[XHBR-MOUNT] probe ok \(url?.path ?? "-", privacy: .public)")
            }
        }
    }

    /// 扩展的实现变了以后，系统里旧的域记录可能还带着老能力集，
    /// 删掉重建一次就能刷新。
    private func reRegister(attempt: Int) {
        guard attempt <= 2 else { return }
        let target = domain
        NSFileProviderManager.remove(target) { error in
            if let error = error {
                self.logger.error("[XHBR-MOUNT] re-register remove failed \(String(describing: error), privacy: .public)")
            }
            NSFileProviderManager.add(target) { addError in
                if let addError = addError {
                    self.logger.error("[XHBR-MOUNT] re-register add failed \(String(describing: addError), privacy: .public)")
                    return
                }
                self.logger.notice("[XHBR-MOUNT] re-registered")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.probe(autoReRegister: attempt < 2)
                }
            }
        }
    }

    private struct ServerHealth {
        let ok: Bool
        let detail: String
    }

    private func probeFilesServer(baseURL: String, token: String) async -> ServerHealth {
        let normalized = Self.normalizedBaseURL(baseURL)
        guard !normalized.isEmpty else {
            return ServerHealth(ok: false, detail: "地址未填写")
        }
        guard var components = URLComponents(string: normalized + "/v1/fs/ping") else {
            return ServerHealth(ok: false, detail: "地址格式无效")
        }
        components.queryItems = [URLQueryItem(name: "t", value: token)]
        guard let url = components.url else {
            return ServerHealth(ok: false, detail: "地址格式无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ServerHealth(ok: false, detail: "无 HTTP 响应")
            }
            guard http.statusCode == 200 else {
                return ServerHealth(ok: false, detail: "HTTP \(http.statusCode)")
            }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let ok = (object?["ok"] as? Bool) == true
            return ServerHealth(ok: ok, detail: ok ? "ok" : "ok=false")
        } catch {
            return ServerHealth(ok: false, detail: error.localizedDescription)
        }
    }

    private static func normalizedBaseURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    private static func endpointBaseURL(host: String, port: Int) -> String? {
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawHost.isEmpty else { return nil }
        let parsedHost: String?
        if rawHost.contains("://") {
            parsedHost = URLComponents(string: rawHost)?.host
        } else {
            parsedHost = rawHost
        }
        guard let parsedHost, !parsedHost.isEmpty else { return nil }
        let usablePort = (1...65535).contains(port) ? port : defaultFilesPort
        var components = URLComponents()
        components.scheme = "http"
        components.host = parsedHost
        components.port = usablePort
        return components.string
    }
}
