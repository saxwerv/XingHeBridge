import Foundation
import Combine
import Network
import UIKit
import SwiftUI
import QuickLookThumbnailing
import UniformTypeIdentifiers
import ImageIO
import AVFoundation
import CryptoKit
import Darwin
import os

// MARK: - 数据模型

struct FileRoot: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var bookmark: Data?
    var readOnly: Bool
    var builtin: Bool
    /// 用户从哪个推荐入口添加的：icloud / onmyiphone / thirdparty / unknown
    var hint: String?
    /// 最近一次确认可访问的时间
    var lastSeen: Date?
}

/// 授权目录的可用性检查结果。
struct RootCheck {
    let ok: Bool
    let message: String
}

struct BridgeError: Error, LocalizedError {
    let status: Int
    let code: String
    let message: String

    var errorDescription: String? { message }

    static func badRequest(_ message: String) -> BridgeError {
        BridgeError(status: 400, code: "bad_request", message: message)
    }

    static func badPath(_ message: String = "invalid path") -> BridgeError {
        BridgeError(status: 403, code: "bad_path", message: message)
    }

    static func notFound(_ message: String = "not found") -> BridgeError {
        BridgeError(status: 404, code: "not_found", message: message)
    }

    static func forbidden(_ message: String = "forbidden") -> BridgeError {
        BridgeError(status: 403, code: "forbidden", message: message)
    }

    static func readOnly() -> BridgeError {
        BridgeError(status: 403, code: "read_only", message: "root is read-only")
    }

    static func conflict(_ message: String) -> BridgeError {
        BridgeError(status: 409, code: "conflict", message: message)
    }
}

// MARK: - 授权目录
//
// iOS 沙箱不允许 App 读取整个“文件”App。华为能看到的范围只有：
// 1) 内置的「星河共享」收件箱；
// 2) 用户在 FileFolderManagerView 里通过系统文件夹选择器亲自授权的文件夹。
// 授权的是文件夹而不是单个文件；该文件夹内的全部内容都会暴露给华为。

final class FolderStore: ObservableObject {
    static let shared = FolderStore()

    @Published private(set) var roots: [FileRoot] = []
    @Published private(set) var fileCounts: [String: Int] = [:]

    private let lock = NSLock()
    private let defaultsKey = "xinghebridge.fileRoots.v1"
    private let countsKey = "xinghebridge.fileRootCounts.v1"
    private let defaults = UserDefaults.standard

    private init() {
        load()
    }

    // MARK: 对外

    func addFolder(url: URL, hint: String = "unknown") throws -> FileRoot {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard access || canEnumerateDirectory(url) else {
            throw BridgeError.forbidden("无法访问选择的目录，请重新选择")
        }
        let bookmark = try url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let name = url.lastPathComponent.isEmpty ? "共享文件夹" : url.lastPathComponent
        let key = url.standardizedFileURL.path
        let root = FileRoot(
            id: UUID().uuidString,
            name: name,
            bookmark: bookmark,
            readOnly: false,
            builtin: false,
            hint: hint,
            lastSeen: Date()
        )
        lock.lock()
        var next = roots
        // 同一个物理目录重复添加时只刷新 bookmark，不产生第二个根目录。
        if let index = next.firstIndex(where: { existing in
            var ignoredStale = false
            guard let bookmark = existing.bookmark,
                  let existingURL = try? URL(
                    resolvingBookmarkData: bookmark,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &ignoredStale
                  ) else {
                return false
            }
            return existingURL.standardizedFileURL.path == key
        }) {
            var merged = next[index]
            merged.bookmark = bookmark
            merged.name = name
            merged.lastSeen = Date()
            if merged.hint == nil || merged.hint == "unknown" { merged.hint = hint }
            next[index] = merged
            roots = next
            lock.unlock()
            persist(next)
            return merged
        } else {
            next.append(root)
        }
        roots = next
        lock.unlock()
        persist(next)
        return root
    }

    func removeRoot(id: String) {
        guard id != "shared" else { return }
        lock.lock()
        let next = roots.filter { $0.id != id }
        let nextCounts = fileCounts.filter { $0.key != id }
        roots = next
        fileCounts = nextCounts
        lock.unlock()
        persist(next)
        persistFileCounts(nextCounts)
    }

    func setReadOnly(id: String, readOnly: Bool) {
        lock.lock()
        var next = roots
        guard let index = next.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        next[index].readOnly = readOnly
        roots = next
        lock.unlock()
        persist(next)
    }

    /// 轻量探活：只验证 bookmark 还能解析、目录还在、还能读。
    func check(id: String) -> RootCheck {
        guard let root = root(id: id) else {
            return RootCheck(ok: false, message: "目录已移除")
        }
        if root.builtin {
            return RootCheck(ok: true, message: "App 内置目录")
        }
        guard let bookmark = root.bookmark else {
            return RootCheck(ok: false, message: "授权已失效，请重新添加")
        }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            return RootCheck(ok: false, message: "授权已失效，请重新添加")
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard access || canEnumerateDirectory(url) else {
            return RootCheck(ok: false, message: "系统已收回访问权限，请重新授权")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return RootCheck(ok: false, message: "目录不存在或已被移动")
        }
        guard let _ = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return RootCheck(ok: false, message: "无法读取目录内容，请重新授权")
        }
        if stale {
            storeRefreshedBookmark(id: id, url: url)
        }
        markSeen(id: id)
        return RootCheck(ok: true, message: stale ? "授权已自动续期" : "可访问")
    }

    /// 授权成功一次就把它写进持久化，下次启动不用再选。
    func markSeen(id: String) {
        lock.lock()
        var next = roots
        guard let index = next.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        next[index].lastSeen = Date()
        roots = next
        lock.unlock()
        persist(next)
    }

    func root(id: String) -> FileRoot? {
        lock.lock()
        let found = roots.first(where: { $0.id == id })
        lock.unlock()
        return found
    }

    func fileCount(for id: String) -> Int? {
        lock.lock()
        let count = fileCounts[id]
        lock.unlock()
        return count
    }

    /// Keep authorization order stable, but let the first non-empty root lead.
    /// Huawei selects the first non-built-in root, so an empty inbox must not
    /// hide File Provider Storage or Documents.
    func orderedRoots() -> [FileRoot] {
        lock.lock()
        let snapshot = roots
        let counts = fileCounts
        lock.unlock()
        return snapshot.enumerated().sorted { left, right in
            let leftCount = counts[left.element.id] ?? 0
            let rightCount = counts[right.element.id] ?? 0
            let leftGroup: Int
            let rightGroup: Int
            if leftCount > 0 {
                leftGroup = left.element.builtin ? 1 : 0
            } else {
                leftGroup = left.element.builtin ? 3 : 2
            }
            if rightCount > 0 {
                rightGroup = right.element.builtin ? 1 : 0
            } else {
                rightGroup = right.element.builtin ? 3 : 2
            }
            if leftGroup != rightGroup { return leftGroup < rightGroup }
            return left.offset < right.offset
        }.map { $0.element }
    }

    /// Merge counts produced by scans; one failed root keeps its previous count.
    func updateFileCounts(_ counts: [String: Int], authorizedIDs: Set<String>) {
        lock.lock()
        var next = fileCounts.filter { authorizedIDs.contains($0.key) }
        for (id, count) in counts where authorizedIDs.contains(id) {
            next[id] = max(0, count)
        }
        fileCounts = next
        lock.unlock()
        persistFileCounts(next)
    }

    /// 打开根目录并持有 security-scoped 访问；调用方必须 close()。
    func openRoot(id: String) throws -> ResolvedRoot {
        guard let root = root(id: id) else {
            throw BridgeError.notFound("root not found")
        }
        if root.builtin {
            let shared = try ensureSharedDirectory()
            return ResolvedRoot(root: root, url: shared, securityScoped: false)
        }
        guard let bookmark = root.bookmark else {
            throw BridgeError.forbidden("授权已失效，请重新添加目录")
        }
        var stale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        let access = url.startAccessingSecurityScopedResource()
        if !access, !canEnumerateDirectory(url) {
            throw BridgeError.forbidden("无法访问授权目录，请重新添加")
        }
        if stale {
            storeRefreshedBookmark(id: root.id, url: url)
        }
        return ResolvedRoot(root: root, url: url, securityScoped: access)
    }

    // MARK: 内部

    private func load() {
        var loaded: [FileRoot] = []
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([FileRoot].self, from: data) {
            loaded = decoded.filter { $0.id != "shared" }
        }
        let shared = FileRoot(id: "shared", name: "星河共享", bookmark: nil, readOnly: false, builtin: true)
        if !loaded.contains(where: { $0.id == "shared" }) {
            loaded.insert(shared, at: 0)
        }
        if let sharedURL = try? ensureSharedDirectory() {
            _ = sharedURL
        }
        roots = loaded
        if let data = defaults.data(forKey: countsKey),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            let authorized = Set(loaded.map(\.id))
            fileCounts = decoded.filter { authorized.contains($0.key) }
        }
        persist(loaded)
        persistFileCounts(fileCounts)
    }

    private func persist(_ next: [FileRoot]) {
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    private func persistFileCounts(_ next: [String: Int]) {
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: countsKey)
        }
    }

    private func storeRefreshedBookmark(id: String, url: URL) {
        guard let refreshed = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else {
            return
        }
        lock.lock()
        var next = roots
        if let index = next.firstIndex(where: { $0.id == id }) {
            next[index].bookmark = refreshed
            roots = next
        }
        lock.unlock()
        persist(next)
    }

    private func canEnumerateDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }

    private func ensureSharedDirectory() throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("星河共享", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }
}

struct ResolvedRoot {
    let root: FileRoot
    let url: URL
    let securityScoped: Bool

    func close() {
        if securityScoped {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

// MARK: - 文件服务

enum FileBridgeScope: String, CaseIterable, Hashable {
    case clipboard
    case continuity
    case files

    /// 每个功能自己的局域网端口；端口与路由 scope 一一对应，互不串。
    var port: UInt16 {
        switch self {
        case .continuity: return FileBridgeServer.continuityPort
        case .clipboard: return FileBridgeServer.clipboardPort
        case .files: return FileBridgeServer.filesPort
        }
    }
}

struct FileBridgeNetworkAddress: Identifiable, Equatable {
    let interface: String
    let address: String

    var id: String { "\(interface):\(address)" }
    var label: String { "\(interface) · \(address)" }
}

/// B 路线：把用户授权目录通过局域网 HTTP 暴露给华为端。
final class FileBridgeServer: ObservableObject {
    static let shared = FileBridgeServer()
    static let continuityPort: UInt16 = 18081
    static let clipboardPort: UInt16 = 18082
    static let filesPort: UInt16 = 18083

    @Published private(set) var running: Bool = false
    @Published private(set) var status: String = "未启动"
    @Published private(set) var localIP: String = "-"
    @Published private(set) var rootCount: Int = 0
    @Published private(set) var lastRequest: String = ""
    @Published private(set) var activeScopes: Set<FileBridgeScope> = []
    @Published private(set) var listeningScopes: Set<FileBridgeScope> = []
    @Published private(set) var portReleased: Bool = true
    /// 当前实际监听的端口：接续 18081 / 剪贴板 18082 / 文管 18083。
    @Published private(set) var port: UInt16 = FileBridgeServer.continuityPort
    /// 只在 listener 进入 ready 后写入；没有实际监听时为 nil。
    @Published private(set) var listeningPort: UInt16?

    let token: String = "xhbr2026"

    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "FileBridge")
    private let store = FolderStore.shared
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.example.xinghebridge.filebridge")
    private let maxHeaderBytes = 32 * 1024
    private let maxChunkBytes = 8 * 1024 * 1024
    private let chunkSize = 128 * 1024
    private let thumbCache = NSCache<NSString, UIImage>()

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var ipTask: Task<Void, Never>?
    private var starting = false

    private init() {
        thumbCache.countLimit = 200
    }

    func bootstrap() {
        setState {
            self.rootCount = self.store.roots.count
        }
        start(scopes: Set(FileBridgeScope.allCases))
    }

    /// 按当前激活功能选择端口并只开放对应 scope 的路由。
    /// 一次只应有一个 scope；若传入多个，则沿用旧的 18081 多路由模式。
    func start(scopes: Set<FileBridgeScope>) {
        // Module startup runs in an async context that may not be on the main
        // actor. Publish the scopes for the UI, but pass them directly to the
        // starter so it cannot observe an empty activeScopes set before the
        // main-queue state update executes.
        setState {
            self.activeScopes = scopes
        }
        start(with: scopes)
    }

    func startAndWait(scopes: Set<FileBridgeScope>) async throws {
        guard scopes.count == 1, let scope = scopes.first else {
            throw BridgeError(
                status: 500,
                code: "server_scope_invalid",
                message: "一次只能启动一个功能端口"
            )
        }
        if isListening(scope: scope) {
            return
        }

        let needsReset = running
            || listenerIsInstalled()
            || !activeScopes.isEmpty
            || !portReleased
            || port != scope.port
        if needsReset {
            let released = await stopAndWait()
            guard released else {
                throw BridgeError(
                    status: 500,
                    code: "server_stop_timeout",
                    message: "端口 \(port) 释放超时"
                )
            }
        }

        start(scopes: scopes)
        for _ in 0..<80 {
            if isListening(scope: scope) {
                return
            }
            if status.hasPrefix("启动失败") || status.hasPrefix("服务异常") {
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let message = isListening(scope: scope)
            ? "端口与 scope 未精确匹配"
            : (status.isEmpty ? "监听未就绪" : status)
        await stopAndWait()
        throw BridgeError(
            status: 500,
            code: "server_start_failed",
            message: message
        )
    }

    func isListening(scope: FileBridgeScope) -> Bool {
        running
            && listenerIsInstalled()
            && listeningPort == scope.port
            && listeningScopes == [scope]
            && activeScopes == [scope]
    }

    func start() {
        start(with: activeScopes)
    }

    private func start(with scopes: Set<FileBridgeScope>) {
        if scopes.isEmpty {
            setState {
                self.status = "未开启功能（仅蓝牙保活）"
            }
            return
        }
        let scope = scopes.contains(.continuity)
            ? FileBridgeScope.continuity
            : (scopes.contains(.clipboard) ? .clipboard : .files)
        let selectedPort = scope.port
        lock.lock()
        let busy = (listener != nil) || starting
        if !busy { starting = true }
        lock.unlock()
        if busy { return }

        guard let nwPort = NWEndpoint.Port(rawValue: selectedPort) else {
            lock.lock()
            starting = false
            lock.unlock()
            setState { self.status = "端口无效" }
            return
        }
        setState {
            self.activeScopes = scopes
            self.port = selectedPort
            self.listeningPort = nil
            self.listeningScopes = []
            self.running = false
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true
            let newListener = try NWListener(using: params, on: nwPort)
            setState {
                self.portReleased = false
            }
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.lock.lock()
                    let isCurrent = self.listener === newListener
                    if isCurrent {
                        self.starting = false
                    }
                    self.lock.unlock()
                    guard isCurrent else {
                        newListener.cancel()
                        return
                    }
                    let ip = self.currentIPAddress()
                    self.setState {
                        self.running = true
                        self.listeningPort = selectedPort
                        self.listeningScopes = self.activeScopes
                        self.portReleased = false
                        self.localIP = ip
                        self.rootCount = self.store.roots.count
                        self.status = "运行中"
                        // A locked iPhone suspends the app and drops the listener.
                        UIApplication.shared.isIdleTimerDisabled = true
                    }
                    self.startIPLoop()
                    self.logger.notice(
                        "[XHBR-FILES] listen scope=\(scope.rawValue, privacy: .public) port=\(Int(selectedPort)) ip=\(ip, privacy: .public)"
                    )
                case .failed(let error):
                    self.lock.lock()
                    let isCurrent = self.listener === newListener
                    if isCurrent {
                        self.listener = nil
                        self.starting = false
                    }
                    self.lock.unlock()
                    guard isCurrent else { return }
                    self.stopIPLoop()
                    self.setState {
                        self.running = false
                        self.listeningPort = nil
                        self.listeningScopes = []
                        self.activeScopes = []
                        self.portReleased = true
                        self.status = "服务异常：\(error.localizedDescription)"
                        UIApplication.shared.isIdleTimerDisabled = false
                    }
                    self.logger.error("[XHBR-FILES] listener failed \(String(describing: error), privacy: .public)")
                case .cancelled:
                    self.lock.lock()
                    let isCurrent = self.listener === newListener
                    if isCurrent {
                        self.listener = nil
                        self.starting = false
                    }
                    let shouldMarkReleased = self.listener == nil && !self.starting
                    self.lock.unlock()
                    if isCurrent {
                        self.stopIPLoop()
                        self.setState {
                            self.running = false
                            self.listeningPort = nil
                            self.listeningScopes = []
                            self.activeScopes = []
                            UIApplication.shared.isIdleTimerDisabled = false
                        }
                    }
                    if shouldMarkReleased {
                        self.setState {
                            self.portReleased = true
                        }
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            lock.lock()
            listener = newListener
            lock.unlock()
            newListener.start(queue: queue)
            let ip = currentIPAddress()
            setState {
                self.localIP = ip
                self.rootCount = self.store.roots.count
            }
            logger.notice(
                "[XHBR-FILES] starting scope=\(scope.rawValue, privacy: .public) port=\(Int(nwPort.rawValue)) ip=\(ip, privacy: .public)"
            )
        } catch {
            lock.lock()
            starting = false
            lock.unlock()
            setState {
                self.status = "启动失败：\(error.localizedDescription)"
                self.portReleased = true
            }
            logger.error("[XHBR-FILES] start failed \(String(describing: error), privacy: .public)")
        }
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        starting = false
        let open = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        setState {
            self.portReleased = false
            self.activeScopes = []
            self.listeningPort = nil
            self.listeningScopes = []
        }
        current?.newConnectionHandler = nil
        current?.cancel()
        open.forEach { $0.cancel() }
        stopIPLoop()
        setState {
            self.running = false
            self.status = "已停止"
            UIApplication.shared.isIdleTimerDisabled = false
            if current == nil {
                self.portReleased = true
            }
        }
        logger.notice("[XHBR-FILES] stopped")
    }

    @discardableResult
    func stopAndWait() async -> Bool {
        stop()
        for _ in 0..<60 {
            if portReleased { return true }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        setState {
            self.status = "端口 \(self.port) 释放超时，请重试"
        }
        return false
    }

    private func scope(for route: String) -> FileBridgeScope? {
        if route.hasPrefix("/v1/clipboard") { return .clipboard }
        if route.hasPrefix("/v1/continuity") { return .continuity }
        if route.hasPrefix("/v1/fs") { return .files }
        return nil
    }

    private func listenerIsInstalled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return listener != nil
    }

    func refreshRoots() {
        setState { self.rootCount = self.store.roots.count }
    }

    func networkAddressCandidates() -> [FileBridgeNetworkAddress] {
        var bridges: [FileBridgeNetworkAddress] = []
        var wifi: [FileBridgeNetworkAddress] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let head = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let current = cursor {
            let entry = current.pointee
            if let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(address.pointee.sa_len)
                if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    var name = ""
                    if let namePointer = entry.ifa_name {
                        name = String(cString: namePointer)
                    }
                    if !ip.isEmpty, ip != "127.0.0.1", !ip.hasPrefix("169.254.") {
                        let candidate = FileBridgeNetworkAddress(
                            interface: name,
                            address: ip
                        )
                        if name.hasPrefix("bridge") {
                            bridges.append(candidate)
                        } else if name.hasPrefix("en") {
                            wifi.append(candidate)
                        }
                    }
                }
            }
            cursor = entry.ifa_next
        }
        // Hotspot uses a bridge address (often 172.20.10.1); same-Wi-Fi uses en0.
        // Cellular and virtual interfaces are not advertised.
        return (bridges + wifi).sorted { left, right in
            let leftRank = Self.networkRank(left)
            let rightRank = Self.networkRank(right)
            if leftRank != rightRank { return leftRank < rightRank }
            return left.interface < right.interface
        }
    }

    func currentIPAddress() -> String {
        networkAddressCandidates().first?.address ?? "-"
    }

    private static func networkRank(_ candidate: FileBridgeNetworkAddress) -> Int {
        if candidate.interface.hasPrefix("bridge"),
           candidate.address.hasPrefix("172.20.10.") {
            return 0
        }
        if candidate.interface.hasPrefix("bridge") { return 1 }
        if candidate.interface == "en0" { return 2 }
        return 3
    }

    // MARK: 连接

    private func handle(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.removeConnection(connection)
            default:
                break
            }
        }
        // NWConnection returned by NWListener is not active until start(queue:) is called.
        // Without this the listener accepts TCP connects but never receives the request.
        connection.start(queue: queue)

        Task { [weak self] in
            guard let self = self else {
                connection.cancel()
                return
            }
            do {
                let request = try await self.readRequest(connection)
                let code = await self.respond(request, connection: connection)
                self.setState {
                    self.lastRequest = "\(request.method) \(request.route) -> \(code)"
                }
            } catch let error as BridgeError {
                _ = await self.sendError(connection, error: error)
            } catch {
                _ = await self.sendError(connection, error: BridgeError(
                    status: 500,
                    code: "internal",
                    message: error.localizedDescription
                ))
            }
            await self.finish(connection)
            try? await Task.sleep(nanoseconds: 120_000_000)
            self.removeConnection(connection)
            connection.cancel()
        }
    }

    private func removeConnection(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private func readRequest(_ connection: NWConnection) async throws -> BridgeRequest {
        let head = try await readHead(connection)
        guard let headerEnd = head.range(of: Data("\r\n\r\n".utf8)) else {
            throw BridgeError.badRequest("incomplete headers")
        }
        let headerData = Data(head[..<headerEnd.lowerBound])
        let initialBody = Data(head[headerEnd.upperBound...])
        var request = try parseRequest(headerData, initialBody: initialBody)
        let length = Int(request.headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= maxChunkBytes + 1024 else {
            throw BridgeError.badRequest("body too large")
        }
        if request.body.count < length {
            request.body = try await readBody(connection, initial: request.body, total: length)
        } else if request.body.count > length {
            request.body = Data(request.body.prefix(length))
        }
        return request
    }

    private func readHead(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            receiveHead(connection, buffer: Data(), continuation: continuation)
        }
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data, continuation: CheckedContinuation<Data, Error>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                continuation.resume(throwing: BridgeError.badRequest("server released"))
                return
            }
            var combined = buffer
            if let data = data, !data.isEmpty {
                combined.append(data)
            }
            if combined.range(of: Data("\r\n\r\n".utf8)) != nil {
                continuation.resume(returning: combined)
                return
            }
            if combined.count > self.maxHeaderBytes {
                continuation.resume(throwing: BridgeError.badRequest("header too large"))
                return
            }
            if let error = error {
                continuation.resume(throwing: error)
                return
            }
            if isComplete {
                continuation.resume(throwing: BridgeError.badRequest("connection closed"))
                return
            }
            self.receiveHead(connection, buffer: combined, continuation: continuation)
        }
    }

    private func readBody(_ connection: NWConnection, initial: Data, total: Int) async throws -> Data {
        var body = initial
        while body.count < total {
            let remaining = total - body.count
            let part: Data? = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: min(65536, remaining)) { data, _, isComplete, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else if let data = data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: BridgeError.badRequest("body incomplete"))
                    } else {
                        continuation.resume(throwing: BridgeError.badRequest("body stalled"))
                    }
                }
            }
            if let part = part {
                body.append(part)
            }
        }
        return body
    }

    private func parseRequest(_ headerData: Data, initialBody: Data) throws -> BridgeRequest {
        guard let text = String(data: headerData, encoding: .utf8) else {
            throw BridgeError.badRequest("bad encoding")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw BridgeError.badRequest("empty request")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            throw BridgeError.badRequest("bad request line")
        }
        let method = String(parts[0]).uppercased()
        var target = String(parts[1])
        if let schemeRange = target.range(of: "://") {
            let rest = target[schemeRange.upperBound...]
            if let slash = rest.firstIndex(of: "/") {
                target = String(rest[slash...])
            } else {
                target = "/"
            }
        }
        var route = target
        var queryText = ""
        if let question = target.firstIndex(of: "?") {
            route = String(target[..<question])
            queryText = String(target[target.index(after: question)...])
        }
        if route.isEmpty { route = "/" }

        var query: [String: String] = [:]
        for pair in queryText.split(separator: "&", omittingEmptySubsequences: false) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv.first else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let rawValue = kv.count > 1 ? String(kv[1]) : ""
            let value = rawValue.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? rawValue
            if !key.isEmpty { query[key] = value }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = value }
        }
        return BridgeRequest(
            method: method,
            route: route,
            query: query,
            headers: headers,
            body: initialBody
        )
    }

    // MARK: 路由

    private func respond(_ request: BridgeRequest, connection: NWConnection) async -> Int {
        guard request.query["t"] == token else {
            return await sendJSON(connection, code: 401, object: [
                "ok": false, "code": "unauthorized", "error": "unauthorized"
            ])
        }
        // 每个功能只在自己的端口上开放自己的路由，避免剪贴板/接续/文管串端口。
        // 启动失败时 ModuleManager 会走 stop，activeScopes 随端口一起清空。
        if let requiredScope = scope(for: request.route),
           !activeScopes.contains(requiredScope) {
            return await sendJSON(connection, code: 403, object: [
                "ok": false,
                "code": "module_disabled",
                "error": "route not enabled on this port"
            ])
        }

        do {
            if request.method == "GET" || request.method == "HEAD" {
                switch request.route {
                case "/v1/fs/ping":
                    return await handlePing(connection)
                case "/v1/clipboard":
                    return await handleClipboard(connection, query: request.query)
                case "/v1/continuity/inbox":
                    return await handleContinuityInbox(connection, query: request.query)
                case "/v1/continuity/file":
                    return try await handleContinuityFile(
                        connection,
                        query: request.query
                    )
                case "/v1/fs/roots":
                    return await handleRoots(connection)
                case "/v1/fs/list":
                    return try await handleList(connection, query: request.query)
                case "/v1/fs/thumb":
                    return try await handleThumb(connection, query: request.query)
                case "/v1/fs/preview":
                    return try await handlePreview(connection, query: request.query)
                case "/v1/fs/content":
                    return try await handleContent(
                        connection,
                        query: request.query,
                        headers: request.headers,
                        headOnly: request.method == "HEAD"
                    )
                default:
                    return await sendJSON(connection, code: 404, object: [
                        "ok": false, "code": "not_found", "error": "not found"
                    ])
                }
            }
            if request.method == "PUT" && request.route == "/v1/fs/content" {
                return try await handleUpload(connection, query: request.query, body: request.body)
            }
            if request.method == "POST" {
                switch request.route {
                case "/v1/continuity/ack":
                    return try await handleContinuityAck(
                        connection,
                        body: request.body
                    )
                case "/v1/clipboard/publish":
                    return try await handleClipboardPublish(
                        connection,
                        body: request.body
                    )
                case "/v1/fs/mkdir":
                    return try await handleMkdir(connection, query: request.query)
                case "/v1/fs/rename":
                    return try await handleRename(connection, query: request.query)
                case "/v1/fs/move":
                    return try await handleMove(connection, query: request.query)
                case "/v1/fs/delete":
                    return try await handleDelete(connection, query: request.query)
                case "/v1/fs/materialize":
                    return try await handleMaterialize(connection, query: request.query)
                default:
                    break
                }
            }
            return await sendJSON(connection, code: 405, object: [
                "ok": false, "code": "bad_request", "error": "method not allowed"
            ])
        } catch let error as BridgeError {
            return await sendError(connection, error: error)
        } catch {
            return await sendJSON(connection, code: 500, object: [
                "ok": false, "code": "internal", "error": error.localizedDescription
            ])
        }
    }

    private func handlePing(_ connection: NWConnection) async -> Int {
        await sendJSON(connection, code: 200, object: [
            "ok": true,
            "app": "xinghebridge",
            "version": 1,
            "mode": "iphone",
            "name": "iPhone · 星河桥",
            "roots": store.orderedRoots().map(rootJSON),
            "capabilities": [
                "read": true,
                "write": true,
                "range": true,
                "thumb": true,
                "upload": true,
                "materialize": true,
                "cloudState": true,
                "continuity": true,
                "continuityFile": true,
                "maxChunk": maxChunkBytes
            ]
        ])
    }

    private func handleClipboard(
        _ connection: NWConnection,
        query: [String: String]
    ) async -> Int {
        let after = UInt64(query["after"] ?? "0") ?? 0
        let limit = min(64, max(1, Int(query["limit"] ?? "") ?? 32))
        let snapshot = ClipboardEventStore.shared.snapshot(
            after: after,
            limit: limit
        )
        var object: [String: Any] = [
            "ok": true,
            "epoch": Int(snapshot.epoch),
            "nextCursor": String(snapshot.nextCursor)
        ]
        let encoded = snapshot.events.map(clipboardEventJSON)
        object["events"] = encoded
        // 兼容旧版华为端：只返回本页最后一条，旧客户端下一次按 cursor
        // 继续取，不会跳过未消费的事件。
        if let event = encoded.last {
            object["event"] = event
        }
        return await sendJSON(connection, code: 200, object: object)
    }

    /// LAN fallback for the Huawei side. It exposes the same shared continuity
    /// store the share extension writes to; relay remains the primary path.
    private func handleContinuityInbox(
        _ connection: NWConnection,
        query: [String: String]
    ) async -> Int {
        let after = UInt64(query["after"] ?? "0") ?? 0
        let limit = min(64, max(1, Int(query["limit"] ?? "") ?? 32))
        let snapshot = ContinuityStore.shared.inbox(after: after, limit: limit)
        let events = snapshot.entries.map { entry -> [String: Any] in
            var object = ContinuityStore.jsonObject(
                for: entry.envelope.record
            )
            object["sharedItem"] = ContinuityStore.jsonObject(
                for: entry.envelope.item
            )
            object["cursor"] = String(entry.cursor)
            object["relayed"] = entry.relayedAt != nil
            return object
        }
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "epoch": Int(snapshot.epoch),
            "events": events,
            "nextCursor": String(snapshot.nextCursor)
        ])
    }

    /// Serves a small continuity file by record id. The id is validated as a
    /// UUID and the file path is derived from the App Group directory; callers
    /// cannot request arbitrary paths or filenames.
    private func handleContinuityFile(
        _ connection: NWConnection,
        query: [String: String]
    ) async throws -> Int {
        guard let id = query["id"], UUID(uuidString: id) != nil else {
            throw BridgeError.badRequest("valid continuity id required")
        }
        let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        guard let envelope = ContinuityStore.shared.envelope(for: id),
              envelope.record.expiresAt > now else {
            throw BridgeError.notFound("continuity file item not found or expired")
        }
        let item = envelope.item
        guard item.kind == .file else {
            throw BridgeError.notFound("continuity item is not a file")
        }
        guard let fileURL = ContinuityFileStore.fileURL(id: id) else {
            throw BridgeError.notFound(
                "continuity file content unavailable; use FileBridge"
            )
        }
        guard let data = try? Data(
            contentsOf: fileURL,
            options: .mappedIfSafe
        ) else {
            throw BridgeError.notFound("continuity file unreadable")
        }

        let mime: String
        if let storedMime = item.mime, !storedMime.isEmpty {
            mime = storedMime
        } else {
            mime = ContinuityFileStore.mime(
                for: fileURL.lastPathComponent
            )
        }
        return await sendBytes(
            connection,
            code: 200,
            contentType: mime,
            data: data
        )
    }

    /// Huawei confirms it opened a direct record. ACK is idempotent; an epoch
    /// mismatch means the client's cursor belongs to an older store and gets
    /// HTTP 409 instead of silently removing the wrong record.
    private func handleContinuityAck(
        _ connection: NWConnection,
        body: Data
    ) async throws -> Int {
        guard !body.isEmpty else {
            throw BridgeError.badRequest("empty continuity ack body")
        }
        let request: ContinuityAckRequest
        do {
            request = try JSONDecoder().decode(
                ContinuityAckRequest.self,
                from: body
            )
        } catch {
            throw BridgeError.badRequest("invalid continuity ack JSON")
        }
        let deviceId = request.deviceId
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let eventId = request.eventId
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !deviceId.isEmpty, !eventId.isEmpty else {
            throw BridgeError.badRequest("deviceId and eventId required")
        }

        switch ContinuityStore.shared.ack(eventId: eventId, epoch: request.epoch) {
        case .epochMismatch(let currentEpoch):
            throw BridgeError.conflict(
                "continuity epoch mismatch (current \(currentEpoch))"
            )
        case .acked(let alreadyAcked, let nextCursor):
            return await sendJSON(connection, code: 200, object: [
                "ok": true,
                "deviceId": deviceId,
                "eventId": eventId,
                "epoch": Int(request.epoch),
                "alreadyAcked": alreadyAcked,
                "nextCursor": String(nextCursor)
            ])
        }
    }

    private func handleClipboardPublish(
        _ connection: NWConnection,
        body: Data
    ) async throws -> Int {
        guard !body.isEmpty else {
            throw BridgeError.badRequest("empty clipboard body")
        }
        let request: ClipboardLocalPublishRequest
        do {
            request = try JSONDecoder().decode(
                ClipboardLocalPublishRequest.self,
                from: body
            )
        } catch {
            throw BridgeError.badRequest("invalid clipboard JSON")
        }

        do {
            let event = try await ClipboardSync.shared.publishExternal(
                text: request.text,
                kind: request.kind,
                expiresAt: request.expiresAt
            )
            return await sendJSON(connection, code: 200, object: [
                "ok": true,
                "epoch": Int(ClipboardEventStore.shared.epoch),
                "event": clipboardEventJSON(event)
            ])
        } catch let error as ClipboardSyncError {
            throw BridgeError(
                status: 400,
                code: "clipboard_rejected",
                message: error.localizedDescription
            )
        }
    }

    private func clipboardEventJSON(_ event: ClipboardDirectEvent) -> [String: Any] {
        [
            "eventId": event.eventId,
            "kind": event.kind,
            "text": event.text,
            "cursor": String(event.cursor),
            "createdAt": event.createdAt,
            "expiresAt": event.expiresAt
        ]
    }

    private func handleRoots(_ connection: NWConnection) async -> Int {
        await sendJSON(connection, code: 200, object: [
            "ok": true,
            "roots": store.orderedRoots().map(rootJSON)
        ])
    }

    private func handleList(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query)
        defer { resolved.close() }
        let offset = max(0, Int(query["offset"] ?? "") ?? 0)
        let limit = min(500, max(1, Int(query["limit"] ?? "") ?? 200))
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
            .contentTypeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ]
        let children: [URL]
        do {
            children = try directoryChildren(at: url, keys: keys)
        } catch {
            logger.error(
                "[XHBR-FILES] list failed root=\(resolved.root.id, privacy: .public) path=\(relative, privacy: .public) url=\(url.path, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            throw BridgeError.forbidden("unable to read directory: \(error.localizedDescription)")
        }
        var entries: [[String: Any]] = []
        entries.reserveCapacity(children.count)
        for child in children {
            entries.append(entryJSON(url: child, rootURL: resolved.url))
        }
        entries.sort { left, right in
            let leftDir = (left["isDir"] as? Bool) ?? false
            let rightDir = (right["isDir"] as? Bool) ?? false
            if leftDir != rightDir { return leftDir }
            let leftName = (left["name"] as? String) ?? ""
            let rightName = (right["name"] as? String) ?? ""
            return leftName.localizedStandardCompare(rightName) == .orderedAscending
        }
        let total = entries.count
        let start = min(offset, total)
        let end = min(total, start + limit)
        let page = start < end ? Array(entries[start..<end]) : []
        let token = directoryChangeToken(rootID: resolved.root.id, relative: relative, entries: entries)
        let changed = query["changeToken"] != token
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "root": resolved.root.id,
            "path": relative,
            "total": total,
            "nextOffset": end,
            "entries": page,
            "changeToken": token,
            "etag": "\"\(token)\"",
            "changed": changed
        ])
    }

    private func handleThumb(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, _, url) = try resolvePath(query)
        defer { resolved.close() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw BridgeError.notFound("thumbnail unavailable")
        }
        // 缩略图不阻塞：只把 iCloud 下载点亮，让华为侧先显示云图标。
        let cloud = await materialize(url: url, timeout: 0)
        if cloud.isCloud && cloud.status != "current" {
            throw BridgeError(status: 404, code: "not_downloaded", message: "icloud item not downloaded")
        }
        let size = min(1024, max(64, Int(query["size"] ?? "") ?? 256))
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0
        let key = "\(url.path)-\(size)-\(mtime)" as NSString
        let image: UIImage
        if let cached = thumbCache.object(forKey: key) {
            image = cached
        } else {
            guard let generated = try await makeThumbnail(url: url, size: size) else {
                throw BridgeError.notFound("thumbnail unavailable")
            }
            thumbCache.setObject(generated, forKey: key)
            image = generated
        }
        guard let data = image.jpegData(compressionQuality: 0.82) else {
            throw BridgeError.notFound("thumbnail unavailable")
        }
        return await sendBytes(connection, code: 200, contentType: "image/jpeg", data: data)
    }

    private func handlePreview(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, _, url) = try resolvePath(query)
        defer { resolved.close() }
        let maxSide = min(4096, max(256, Int(query["max"] ?? "") ?? 2048))
        guard isImage(url) else {
            throw BridgeError(status: 415, code: "unsupported", message: "preview only supports images")
        }
        let cloud = await materialize(url: url, timeout: 12)
        if cloud.isCloud && cloud.status != "current" {
            throw BridgeError(
                status: 409,
                code: "not_downloaded",
                message: "正在从 iCloud 下载，请稍后重试"
            )
        }
        guard let image = UIImage(contentsOfFile: url.path) else {
            throw BridgeError.notFound("image unavailable")
        }
        let resized = resize(image: image, maxSide: CGFloat(maxSide))
        guard let data = resized.jpegData(compressionQuality: 0.88) else {
            throw BridgeError.notFound("preview unavailable")
        }
        return await sendBytes(connection, code: 200, contentType: "image/jpeg", data: data)
    }

    private func handleContent(
        _ connection: NWConnection,
        query: [String: String],
        headers: [String: String],
        headOnly: Bool
    ) async throws -> Int {
        if let id = query["id"], UUID(uuidString: id) != nil {
            return try await handleContinuityFile(connection, query: query)
        }
        let (resolved, _, url) = try resolvePath(query)
        defer { resolved.close() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw BridgeError.notFound("file not found")
        }
        // iCloud 占位文件先拉原文件，避免把 0 字节的光标文件当成真文件发出去。
        let cloud = await materialize(url: url, timeout: 20)
        if cloud.isCloud && cloud.status != "current" {
            throw BridgeError(
                status: 409,
                code: "not_downloaded",
                message: "正在从 iCloud 下载，请稍后重试"
            )
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let total = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let mtime = (attributes[.modificationDate] as? Date) ?? Date()
        let etag = "\"\(total)-\(Int64(mtime.timeIntervalSince1970))\""
        var start = 0
        var end = max(0, total - 1)
        var partial = false
        if let range = headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if spec.count == 2 {
                start = Int(spec[0]) ?? 0
                if !spec[1].isEmpty {
                    end = Int(spec[1]) ?? (total - 1)
                }
            }
            if start < 0 || start >= total {
                throw BridgeError(status: 416, code: "bad_request", message: "range not satisfiable")
            }
            end = min(end, total - 1)
            partial = true
        }
        let length = total == 0 ? 0 : max(0, end - start + 1)
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var responseHeaders: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(length)",
            "Accept-Ranges": "bytes",
            "ETag": etag,
            "Last-Modified": Self.httpDate(mtime)
        ]
        if partial {
            responseHeaders["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        try await sendHead(connection, code: partial ? 206 : 200, headers: responseHeaders)
        if headOnly || length == 0 { return partial ? 206 : 200 }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw BridgeError.notFound("file unavailable")
        }
        defer { try? handle.close() }
        if start > 0 {
            try handle.seek(toOffset: UInt64(start))
        }
        var remaining = length
        while remaining > 0 {
            let readSize = min(chunkSize, remaining)
            let data = try handle.read(upToCount: readSize) ?? Data()
            if data.isEmpty { break }
            try await sendBody(connection, data)
            remaining -= data.count
        }
        return partial ? 206 : 200
    }

    private func handleUpload(_ connection: NWConnection, query: [String: String], body: Data) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query, allowMissing: true)
        defer { resolved.close() }
        guard !resolved.root.readOnly else { throw BridgeError.readOnly() }
        guard !relative.isEmpty else { throw BridgeError.badRequest("path required") }

        let total = Int(query["total"] ?? "") ?? body.count
        let offset = max(0, Int(query["offset"] ?? "") ?? 0)
        guard total >= 0, offset <= total else {
            throw BridgeError.badRequest("bad offset")
        }
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appendingPathComponent(".\(url.lastPathComponent).xhbr-part")
        if offset == 0 {
            if FileManager.default.fileExists(atPath: temp.path) {
                try FileManager.default.removeItem(at: temp)
            }
            FileManager.default.createFile(atPath: temp.path, contents: nil)
        }
        let tempAttributes = try? FileManager.default.attributesOfItem(atPath: temp.path)
        let existingSize = (tempAttributes?[.size] as? NSNumber)?.intValue ?? 0
        guard existingSize == offset else {
            throw BridgeError.conflict("upload offset mismatch")
        }
        let handle = try FileHandle(forWritingTo: temp)
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: body)
        try handle.close()

        let received = offset + body.count
        let completed = received >= total
        if completed {
            if let expected = query["sha256"], !expected.isEmpty {
                let actual = try Self.sha256(file: temp)
                guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw BridgeError.conflict("sha256 mismatch")
                }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.moveItem(at: temp, to: url)
        }
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "received": received,
            "completed": completed
        ])
    }

    private func handleMkdir(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query, allowMissing: true)
        defer { resolved.close() }
        guard !resolved.root.readOnly else { throw BridgeError.readOnly() }
        guard !relative.isEmpty else { throw BridgeError.badRequest("path required") }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "entry": entryJSON(url: url, rootURL: resolved.url)
        ])
    }

    private func handleRename(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query)
        defer { resolved.close() }
        guard !resolved.root.readOnly else { throw BridgeError.readOnly() }
        guard !relative.isEmpty else { throw BridgeError.badRequest("path required") }
        guard let newName = query["name"], isValidName(newName) else {
            throw BridgeError.badRequest("invalid name")
        }
        let target = url.deletingLastPathComponent().appendingPathComponent(newName)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw BridgeError.conflict("target already exists")
        }
        try FileManager.default.moveItem(at: url, to: target)
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "entry": entryJSON(url: target, rootURL: resolved.url)
        ])
    }

    private func handleMove(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (sourceRoot, sourceRelative, sourceURL) = try resolvePath(query)
        defer { sourceRoot.close() }
        guard !sourceRoot.root.readOnly else { throw BridgeError.readOnly() }
        guard !sourceRelative.isEmpty else { throw BridgeError.badRequest("path required") }
        let toRootID = query["toRoot"] ?? sourceRoot.root.id
        let toPath = query["toPath"] ?? ""
        let (targetRoot, _, requestedTarget) = try resolvePath([
            "root": toRootID,
            "path": toPath
        ], allowMissing: true)
        defer { targetRoot.close() }
        guard !targetRoot.root.readOnly else { throw BridgeError.readOnly() }
        var target = requestedTarget
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue {
            target = target.appendingPathComponent(sourceURL.lastPathComponent)
        }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw BridgeError.conflict("target already exists")
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: sourceURL, to: target)
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "entry": entryJSON(url: target, rootURL: targetRoot.url)
        ])
    }

    private func handleDelete(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query)
        defer { resolved.close() }
        guard !resolved.root.readOnly else { throw BridgeError.readOnly() }
        guard !relative.isEmpty else { throw BridgeError.badRequest("path required") }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw BridgeError.notFound("file not found")
        }
        if isDirectory.boolValue {
            let children = try FileManager.default.contentsOfDirectory(atPath: url.path)
            guard children.isEmpty else {
                throw BridgeError.conflict("directory not empty")
            }
        }
        try FileManager.default.removeItem(at: url)
        return await sendJSON(connection, code: 200, object: ["ok": true])
    }

    /// 让 iCloud 占位文件开始下载，并按需等待。
    private func handleMaterialize(_ connection: NWConnection, query: [String: String]) async throws -> Int {
        let (resolved, relative, url) = try resolvePath(query)
        defer { resolved.close() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw BridgeError.notFound("file not found")
        }
        let wait = min(60, max(0, Int(query["wait"] ?? "") ?? 15))
        let first = cloudState(url)
        let final = await materialize(url: url, timeout: TimeInterval(wait))
        let ready = final.status == "current" || !final.isCloud
        return await sendJSON(connection, code: 200, object: [
            "ok": true,
            "path": relative,
            "cloud": first.isCloud,
            "status": final.isCloud ? final.status : "local",
            "percent": final.percent,
            "ready": ready,
            "size": fileSizeOnDisk(url)
        ])
    }

    // MARK: 路径与条目

    private func resolvePath(_ query: [String: String], allowMissing: Bool = false) throws -> (ResolvedRoot, String, URL) {
        guard let rootID = query["root"], !rootID.isEmpty else {
            throw BridgeError.badRequest("root required")
        }
        let resolved = try store.openRoot(id: rootID)
        do {
            let relative = try normalizedRelative(query["path"] ?? "")
            let url = try safeURL(root: resolved.url, relative: relative, allowMissing: allowMissing)
            return (resolved, relative, url)
        } catch {
            resolved.close()
            throw error
        }
    }

    private func normalizedRelative(_ raw: String) throws -> String {
        guard !raw.contains("\0") else { throw BridgeError.badPath("null byte") }
        let value = raw.replacingOccurrences(of: "\\", with: "/")
        guard !value.hasPrefix("/") else { throw BridgeError.badPath("absolute path") }
        let parts = value.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.contains("..") else { throw BridgeError.badPath("parent traversal") }
        return parts.filter { $0 != "." && !$0.isEmpty }.joined(separator: "/")
    }

    private func safeURL(root: URL, relative: String, allowMissing: Bool) throws -> URL {
        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL
        if relative.isEmpty { return rootResolved }
        let parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.last, isValidName(name) else {
            throw BridgeError.badPath("invalid name")
        }
        let parentRelative = parts.dropLast().joined(separator: "/")
        let parent = parentRelative.isEmpty
            ? rootResolved
            : rootResolved.appendingPathComponent(parentRelative, isDirectory: true)
        let parentResolved = parent.resolvingSymlinksInPath().standardizedFileURL
        guard isWithin(rootResolved, parentResolved) else {
            throw BridgeError.badPath("symlink escape")
        }
        let candidate = parentResolved.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: candidate.path) {
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard isWithin(rootResolved, resolved) else {
                throw BridgeError.badPath("symlink escape")
            }
            return resolved
        }
        guard allowMissing else { throw BridgeError.notFound("file not found") }
        return candidate.standardizedFileURL
    }

    private func isWithin(_ root: URL, _ url: URL) -> Bool {
        url.path == root.path || url.path.hasPrefix(root.path + "/")
    }

    private func directoryChildren(at url: URL, keys: [URLResourceKey]) throws -> [URL] {
        let manager = FileManager.default
        do {
            return try manager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        } catch let directError {
            var coordinationError: NSError?
            var coordinated: [URL]?
            var operationError: Error?
            NSFileCoordinator().coordinate(
                readingItemAt: url,
                options: [.withoutChanges],
                error: &coordinationError
            ) { readURL in
                do {
                    coordinated = try manager.contentsOfDirectory(
                        at: readURL,
                        includingPropertiesForKeys: keys,
                        options: [.skipsHiddenFiles]
                    )
                } catch {
                    operationError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let coordinated {
                logger.notice(
                    "[XHBR-FILES] coordinated list recovered \(url.path, privacy: .public)"
                )
                return coordinated
            }
            if let operationError { throw operationError }
            throw directError
        }
    }

    private func directoryChangeToken(
        rootID: String,
        relative: String,
        entries: [[String: Any]]
    ) -> String {
        var material = "\(rootID)|\(relative)|\(entries.count)"
        for entry in entries {
            let name = (entry["name"] as? String) ?? ""
            let path = (entry["path"] as? String) ?? ""
            let isDir = (entry["isDir"] as? Bool) == true ? "1" : "0"
            let size = String(describing: entry["size"] ?? 0)
            let mtime = String(describing: entry["mtime"] ?? 0)
            material += "|\(path)|\(name)|\(isDir)|\(size)|\(mtime)"
        }
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    private func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private func entryJSON(url: URL, rootURL: URL) -> [String: Any] {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
            .contentTypeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ])
        var directoryFlag: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &directoryFlag)
        let isDir = values?.isDirectory ?? (exists && directoryFlag.boolValue)
        let rootPath = rootURL.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let relative: String
        if path == rootPath {
            relative = ""
        } else if path.hasPrefix(rootPath + "/") {
            relative = String(path.dropFirst(rootPath.count + 1))
        } else {
            relative = url.lastPathComponent
        }
        let name = url.lastPathComponent
        let mtime = Int64((values?.contentModificationDate ?? Date.distantPast).timeIntervalSince1970 * 1000)
        let kind = isDir ? "dir" : kindFor(url: url, type: values?.contentType)
        let ext = url.pathExtension.lowercased()
        let cloud = cloudState(values)
        return [
            "name": name,
            "path": relative,
            "isDir": isDir,
            "size": isDir ? 0 : (values?.fileSize ?? 0),
            "mtime": mtime,
            "kind": kind,
            "ext": ext,
            "thumb": !isDir && (kind == "image" || kind == "video" || kind == "pdf"),
            "downloading": cloud.downloading,
            "cloud": cloud.isCloud,
            "downloadStatus": cloud.status,
            "downloadPercent": cloud.percent
        ]
    }

    private struct CloudState {
        let isCloud: Bool
        let downloading: Bool
        let status: String
        let percent: Int
    }

    /// iCloud 占位文件：没下载时读出来是 0 字节，必须区分「空文件」和「还没拉下来」。
    private func cloudState(_ values: URLResourceValues?) -> CloudState {
        guard let values = values, values.isUbiquitousItem == true else {
            return CloudState(isCloud: false, downloading: false, status: "local", percent: 100)
        }
        let raw = values.ubiquitousItemDownloadingStatus
        // .current 和 .downloaded 本地都有完整副本，可以直接发；其余都算还没拉下来。
        if raw == URLUbiquitousItemDownloadingStatus.current
            || raw == URLUbiquitousItemDownloadingStatus.downloaded {
            return CloudState(isCloud: true, downloading: false, status: "current", percent: 100)
        }
        return CloudState(isCloud: true, downloading: true, status: "notDownloaded", percent: 0)
    }

    private func cloudState(_ url: URL) -> CloudState {
        let values = try? url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ])
        return cloudState(values)
    }

    private func hasBytesOnDisk(_ url: URL) -> Bool {
        fileSizeOnDisk(url) > 0
    }

    private func fileSizeOnDisk(_ url: URL) -> Int {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else { return 0 }
        return number.intValue
    }

    /// 触发 iCloud 下载；`timeout` 为 0 时只发起不等待。
    @discardableResult
    private func materialize(url: URL, timeout: TimeInterval) async -> CloudState {
        var state = cloudState(url)
        guard state.isCloud else { return state }
        if state.status == "current" { return state }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            logger.notice("[XHBR-FILES] icloud download start \(url.lastPathComponent, privacy: .public)")
        } catch {
            logger.error("[XHBR-FILES] icloud download failed \(String(describing: error), privacy: .public)")
        }
        guard timeout > 0 else { return state }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 400_000_000)
            state = cloudState(url)
            if state.status == "current" {
                return state
            }
        }
        return state
    }

    private func rootJSON(_ root: FileRoot) -> [String: Any] {
        var object: [String: Any] = [
            "id": root.id,
            "name": root.name,
            "readOnly": root.readOnly,
            "builtin": root.builtin,
            "hint": root.hint ?? (root.builtin ? "builtin" : "unknown")
        ]
        if let count = store.fileCount(for: root.id) {
            object["fileCount"] = count
        }
        return object
    }

    private func kindFor(url: URL, type: UTType?) -> String {
        let resolved = type ?? UTType(filenameExtension: url.pathExtension)
        guard let resolved = resolved else { return "file" }
        if resolved.conforms(to: .image) { return "image" }
        if resolved.conforms(to: .movie) || resolved.conforms(to: .video) { return "video" }
        if resolved.conforms(to: .audio) { return "audio" }
        if resolved.conforms(to: .pdf) { return "pdf" }
        if resolved.conforms(to: .text) { return "text" }
        if resolved.conforms(to: .archive) { return "archive" }
        if resolved.conforms(to: .content) { return "doc" }
        return "file"
    }

    private func isImage(_ url: URL) -> Bool {
        if let type = UTType(filenameExtension: url.pathExtension) {
            return type.conforms(to: .image)
        }
        return false
    }

    // MARK: 缩略图

    private func makeThumbnail(url: URL, size: Int) async throws -> UIImage? {
        if isImage(url), let image = UIImage(contentsOfFile: url.path) {
            return resize(image: image, maxSide: CGFloat(size))
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: CGSize(width: size, height: size),
                scale: 2.0,
                representationTypes: .thumbnail
            )
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, error in
                if let image = representation?.uiImage {
                    continuation.resume(returning: image)
                } else if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func resize(image: UIImage, maxSide: CGFloat) -> UIImage {
        let width = image.size.width
        let height = image.size.height
        guard width > 0, height > 0 else { return image }
        let scale = min(1, maxSide / max(width, height))
        let target = CGSize(width: max(1, width * scale), height: max(1, height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    // MARK: HTTP 输出

    private func sendJSON(_ connection: NWConnection, code: Int, object: [String: Any]) async -> Int {
        do {
            let body = try JSONSerialization.data(withJSONObject: object, options: [])
            try await sendHead(connection, code: code, headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(body.count)"
            ])
            try await sendBody(connection, body)
        } catch {
            logger.error("[XHBR-FILES] send json failed \(String(describing: error), privacy: .public)")
        }
        return code
    }

    private func sendError(_ connection: NWConnection, error: BridgeError) async -> Int {
        await sendJSON(connection, code: error.status, object: [
            "ok": false,
            "code": error.code,
            "error": error.message
        ])
    }

    private func sendBytes(_ connection: NWConnection, code: Int, contentType: String, data: Data) async -> Int {
        do {
            try await sendHead(connection, code: code, headers: [
                "Content-Type": contentType,
                "Content-Length": "\(data.count)"
            ])
            try await sendBody(connection, data)
        } catch {
            logger.error("[XHBR-FILES] send bytes failed \(String(describing: error), privacy: .public)")
        }
        return code
    }

    private func sendHead(_ connection: NWConnection, code: Int, headers: [String: String]) async throws {
        var merged = headers
        merged["Connection"] = "close"
        merged["Cache-Control"] = "no-store"
        var text = "HTTP/1.1 \(code) \(Self.reason(code))\r\n"
        for (key, value) in merged.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"
        try await sendBody(connection, Data(text.utf8))
    }

    private func sendBody(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func finish(_ connection: NWConnection) async {
        let gate = FileOnceFlag()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                if gate.claim() {
                    continuation.resume()
                }
            })
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if gate.claim() {
                    continuation.resume()
                }
            }
        }
    }

    private func setState(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func startIPLoop() {
        stopIPLoop()
        ipTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { return }
                let ip = self.currentIPAddress()
                self.setState {
                    if self.localIP != ip { self.localIP = ip }
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func stopIPLoop() {
        ipTask?.cancel()
        ipTask = nil
    }

    private static func sha256(file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        default: return "OK"
        }
    }
}

private struct ContinuityAckRequest: Codable {
    let deviceId: String
    let epoch: UInt32
    let eventId: String
}

private struct BridgeRequest {
    let method: String
    let route: String
    let query: [String: String]
    let headers: [String: String]
    var body: Data
}

private final class FileOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
