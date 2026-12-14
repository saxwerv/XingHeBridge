import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Darwin
import os

// MARK: - 推荐位置

/// 首次使用时给用户摆三个「点一次就够」的入口。
private struct SuggestedLocation: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let tip: String

    static let all: [SuggestedLocation] = [
        SuggestedLocation(
            id: "icloud",
            title: "iCloud 云盘",
            subtitle: "iCloud Drive 里的任意文件夹",
            icon: "icloud",
            tip: "点开后点左上角「浏览」→「iCloud 云盘」→ 选一个文件夹，可以一次多选几个。"
        ),
        SuggestedLocation(
            id: "onmyiphone",
            title: "我的 iPhone",
            subtitle: "本机文件、下载、其他 App 的文件夹",
            icon: "iphone",
            tip: "点开后点左上角「浏览」→「我的 iPhone」→ 进到 App 或文件夹再选。"
        ),
        SuggestedLocation(
            id: "thirdparty",
            title: "第三方 App",
            subtitle: "微信、QQ、网盘导出的目录",
            icon: "square.grid.2x2",
            tip: "点开后点左上角「浏览」→ 找到对应 App 的文件夹，选它下面的目录。"
        )
    ]
}

private func hintLabel(_ hint: String?) -> String {
    switch hint ?? "" {
    case "icloud": return "iCloud 云盘"
    case "onmyiphone": return "我的 iPhone"
    case "thirdparty": return "第三方 App"
    case "builtin": return "内置"
    default: return "已授权"
    }
}

private func hintIcon(_ hint: String?) -> String {
    switch hint ?? "" {
    case "icloud": return "icloud"
    case "onmyiphone": return "iphone"
    case "thirdparty": return "square.grid.2x2"
    default: return "folder"
    }
}

private func relativeTime(_ date: Date?) -> String {
    guard let date = date else { return "尚未确认" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: Date())
}

struct BridgeFileChangeEvent: Codable {
    let type: String
    let root: String
    let op: String
    let path: String
    let size: Int64
    let mtime: Int64
    let fromPath: String?
    let total: Int

    var fingerprint: String {
        "\(root)|\(op)|\(fromPath ?? "")|\(path)|\(size)|\(mtime)|\(total)"
    }

    var data: Data? {
        guard let json = compactJSON(maxBytes: 179) else { return nil }
        return Data(json.utf8)
    }

    /// 去掉 UI 不需要的 fromPath，并保证 1 字节帧头 + JSON <= 180 字节。
    func compactJSON(maxBytes: Int) -> String? {
        var value = path
        while true {
            let candidate = CompactBridgeFileChangeEvent(
                type: type,
                root: root,
                op: op,
                path: value,
                size: size,
                mtime: mtime,
                total: total
            )
            guard let data = try? JSONEncoder().encode(candidate) else { return nil }
            if data.count <= maxBytes {
                return String(data: data, encoding: .utf8)
            }
            guard !value.isEmpty else { return nil }
            value = String(value.dropFirst())
        }
    }
}

private struct CompactBridgeFileChangeEvent: Codable {
    let type: String
    let root: String
    let op: String
    let path: String
    let size: Int64
    let mtime: Int64
    let total: Int
}

private struct BridgeFileFingerprint: Codable, Equatable {
    let isDirectory: Bool
    let size: Int64
    let mtime: Int64
}

private struct BridgeFilesSnapshot: Codable {
    var revision: Int = 0
    var roots: [String: [String: BridgeFileFingerprint]] = [:]
}

/// 只扫描 FolderStore 中用户授权的根和“星河共享/收件箱”。
/// 扫描由 App 活跃、显式文件变更或根目录 vnode 事件触发，不做内容轮询。
final class FileChangeMonitor: ObservableObject {
    static let shared = FileChangeMonitor()

    @Published private(set) var totalFiles: Int = 0
    @Published private(set) var rootCounts: [String: Int] = [:]
    @Published private(set) var lastScanAt: Date?
    @Published private(set) var lastEventCount: Int = 0

    private struct ActiveRoot {
        let id: String
        let name: String
        let url: URL
        let close: () -> Void
    }

    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "FileChanges")
    private let scanQueue = DispatchQueue(label: "com.example.xinghebridge.files.changes")
    private let eventLock = NSLock()
    private let scanLock = NSLock()
    private let pendingKey = "xinghebridge.files.pendingChanges.v1"
    private let snapshotURL: URL
    private let maxDirectoryWatchers = 4096

    private var snapshot = BridgeFilesSnapshot()
    private var started = false
    private var scanning = false
    private var rescanRequested = false
    private var appIsActive = true
    private var observers: [NSObjectProtocol] = []
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var recentEvents: [String: TimeInterval] = [:]
    private var pendingEvents: [BridgeFileChangeEvent] = []
    private var eventSink: ((Data) -> Void)?

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("XingheBridge", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: support,
            withIntermediateDirectories: true
        )
        snapshotURL = support.appendingPathComponent("files-change-state-v1.json")
        loadSnapshot()
        if let data = UserDefaults.standard.data(forKey: pendingKey),
           let decoded = try? JSONDecoder().decode(
                [BridgeFileChangeEvent].self,
                from: data
           ) {
            pendingEvents = decoded
        }
    }

    /// BLE 接入层注入；只发送 JSON 元数据，不把文件字节交给 BLE。
    var bleEventSender: ((Data) -> Void)? {
        get {
            eventLock.lock()
            defer { eventLock.unlock() }
            return eventSink
        }
        set {
            eventLock.lock()
            eventSink = newValue
            eventLock.unlock()
            flushPendingEvents()
        }
    }

    func start() {
        guard !started else { return }
        started = true
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setAppActive(true)
            self?.flushPendingEvents()
            self?.scanNow()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setAppActive(false)
        })
        scanNow()
    }

    func scanNow() {
        DispatchQueue.main.async {
            let authorized = FolderStore.shared.roots
            let roots = authorized.compactMap { root -> ActiveRoot? in
                guard let resolved = try? FolderStore.shared.openRoot(id: root.id) else {
                    return nil
                }
                return ActiveRoot(
                    id: root.id,
                    name: root.name,
                    url: resolved.url,
                    close: { resolved.close() }
                )
            }
            self.enqueueScan(roots, authorizedIDs: Set(authorized.map(\.id)))
        }
    }

    private func enqueueScan(_ roots: [ActiveRoot], authorizedIDs: Set<String>) {
        scanLock.lock()
        if scanning {
            rescanRequested = true
            scanLock.unlock()
            return
        }
        scanning = true
        scanLock.unlock()

        scanQueue.async { [weak self] in
            guard let self else { return }
            self.performScan(roots, authorizedIDs: authorizedIDs)
            self.scanLock.lock()
            self.scanning = false
            let again = self.rescanRequested
            self.rescanRequested = false
            self.scanLock.unlock()
            if again {
                self.scanNow()
            }
        }
    }

    private func performScan(_ roots: [ActiveRoot], authorizedIDs: Set<String>) {
        var nextRoots: [String: [String: BridgeFileFingerprint]] = [:]
        var counts: [String: Int] = [:]
        var events: [BridgeFileChangeEvent] = []
        var scannedIDs = Set<String>()
        var desiredWatcherKeys = Set<String>()

        for root in roots {
            defer { root.close() }
            guard let current = scanTree(root.url) else { continue }
            scannedIDs.insert(root.id)
            nextRoots[root.id] = current
            let directories = current.compactMap { path, fingerprint in
                fingerprint.isDirectory ? path : nil
            }
            desiredWatcherKeys.formUnion(installWatchers(
                rootID: root.id,
                rootURL: root.url,
                directories: directories
            ))
            counts[root.id] = current.values.reduce(into: 0) { value, fingerprint in
                if !fingerprint.isDirectory {
                    value += 1
                }
            }

            guard let previous = snapshot.roots[root.id] else {
                if !snapshot.roots.isEmpty {
                    events.append(BridgeFileChangeEvent(
                        type: "files.changed",
                        root: root.id,
                        op: "add",
                        path: "",
                        size: 0,
                        mtime: Int64(Date().timeIntervalSince1970 * 1000),
                        fromPath: nil,
                        total: counts[root.id] ?? 0
                    ))
                }
                continue
            }
            events.append(contentsOf: diff(
                root: root.id,
                previous: previous,
                current: current,
                total: counts[root.id] ?? 0
            ))
        }

        for (rootID, oldRoot) in snapshot.roots
            where authorizedIDs.contains(rootID) && !scannedIDs.contains(rootID) {
            nextRoots[rootID] = oldRoot
            counts[rootID] = oldRoot.values.reduce(into: 0) {
                value, fingerprint in
                if !fingerprint.isDirectory {
                    value += 1
                }
            }
            if !scannedIDs.contains(rootID) {
                for key in watchers.keys where key.hasPrefix(rootID + "|") {
                    desiredWatcherKeys.insert(key)
                }
            }
        }

        let previousRoots = Set(snapshot.roots.keys)
        for rootID in previousRoots.subtracting(authorizedIDs) {
            events.append(BridgeFileChangeEvent(
                type: "files.changed",
                root: rootID,
                op: "remove",
                path: "",
                size: 0,
                mtime: Int64(Date().timeIntervalSince1970 * 1000),
                fromPath: nil,
                total: 0
            ))
        }

        snapshot.roots = nextRoots
        let staleWatcherKeys = watchers.keys.filter {
            !desiredWatcherKeys.contains($0)
        }
        for key in staleWatcherKeys {
            watchers.removeValue(forKey: key)?.cancel()
        }
        if !events.isEmpty {
            snapshot.revision += 1
        }
        saveSnapshot()

        let total = counts.values.reduce(0, +)
        let revision = snapshot.revision
        publish {
            FolderStore.shared.updateFileCounts(counts, authorizedIDs: authorizedIDs)
            self.rootCounts = counts
            self.totalFiles = total
            self.lastScanAt = Date()
            self.lastEventCount = events.count
        }
        logger.notice(
            "[XHBR-CHANGE] files scan roots=\(scannedIDs.count) files=\(total) events=\(events.count) revision=\(revision)"
        )
        deliver(events)
    }

    private func scanTree(_ rootURL: URL) -> [String: BridgeFileFingerprint]? {
        let root = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { [weak self] url, error in
                self?.logger.error(
                    "[XHBR-CHANGE] enumerate failed \(url.path, privacy: .public) \(String(describing: error), privacy: .public)"
                )
                return true
            }
        ) else {
            return nil
        }

        var result: [String: BridgeFileFingerprint] = [:]
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if name.hasSuffix(".xhbr-part") {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                continue
            }
            let path = url.standardizedFileURL.path
            let rootPath = root.path
            guard path.hasPrefix(rootPath + "/") else { continue }
            let relative = String(path.dropFirst(rootPath.count + 1))
            let modified = Int64(
                (values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000
            )
            result[relative] = BridgeFileFingerprint(
                isDirectory: values.isDirectory ?? false,
                size: Int64(values.fileSize ?? 0),
                mtime: modified
            )
        }
        return result
    }

    private func diff(
        root: String,
        previous: [String: BridgeFileFingerprint],
        current: [String: BridgeFileFingerprint],
        total: Int
    ) -> [BridgeFileChangeEvent] {
        var added = Set(current.keys.filter { previous[$0] == nil })
        var removed = Set(previous.keys.filter { current[$0] == nil })
        var updated = Set<String>()
        for path in current.keys where previous[path] != nil {
            if previous[path] != current[path] {
                updated.insert(path)
            }
        }

        var events: [BridgeFileChangeEvent] = []
        let removedGroups = Dictionary(grouping: removed) { path in
            fingerprintKey(previous[path])
        }
        let addedGroups = Dictionary(grouping: added) { path in
            fingerprintKey(current[path])
        }
        for (fingerprint, oldPaths) in removedGroups {
            guard oldPaths.count == 1,
                  let newPaths = addedGroups[fingerprint],
                  newPaths.count == 1,
                  let oldPath = oldPaths.first,
                  let newPath = newPaths.first else {
                continue
            }
            removed.remove(oldPath)
            added.remove(newPath)
            let value = current[newPath]
            events.append(BridgeFileChangeEvent(
                type: "files.changed",
                root: root,
                op: "rename",
                path: newPath,
                size: value?.size ?? 0,
                mtime: value?.mtime ?? 0,
                fromPath: oldPath,
                total: total
            ))
        }

        for path in removed.sorted() {
            let value = previous[path]
            events.append(BridgeFileChangeEvent(
                type: "files.changed",
                root: root,
                op: "remove",
                path: path,
                size: value?.size ?? 0,
                mtime: value?.mtime ?? 0,
                fromPath: nil,
                total: total
            ))
        }
        for path in added.sorted() {
            let value = current[path]
            events.append(BridgeFileChangeEvent(
                type: "files.changed",
                root: root,
                op: "add",
                path: path,
                size: value?.size ?? 0,
                mtime: value?.mtime ?? 0,
                fromPath: nil,
                total: total
            ))
        }
        for path in updated.sorted() {
            let value = current[path]
            events.append(BridgeFileChangeEvent(
                type: "files.changed",
                root: root,
                op: "update",
                path: path,
                size: value?.size ?? 0,
                mtime: value?.mtime ?? 0,
                fromPath: nil,
                total: total
            ))
        }
        return events
    }

    private func fingerprintKey(_ value: BridgeFileFingerprint?) -> String {
        guard let value else { return "missing" }
        return "\(value.isDirectory)|\(value.size)|\(value.mtime)"
    }

    private func deliver(_ events: [BridgeFileChangeEvent]) {
        guard !events.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        eventLock.lock()
        recentEvents = recentEvents.filter { now - $0.value < 300 }
        var fresh: [BridgeFileChangeEvent] = []
        for event in events {
            if let emittedAt = recentEvents[event.fingerprint],
               now - emittedAt < 5 {
                continue
            }
            recentEvents[event.fingerprint] = now
            fresh.append(event)
        }
        let sink = eventSink ?? defaultEventSink()
        if !appIsActive {
            pendingEvents.append(contentsOf: fresh)
            persistPendingEventsLocked()
        }
        eventLock.unlock()

        guard appIsActive else { return }
        for event in fresh {
            guard let data = event.data else { continue }
            DispatchQueue.main.async {
                sink(data)
            }
        }
        logger.notice("[XHBR-CHANGE] files events sent=\(fresh.count)")
    }

    private func flushPendingEvents() {
        eventLock.lock()
        guard appIsActive, !pendingEvents.isEmpty else {
            eventLock.unlock()
            return
        }
        let sink = eventSink ?? defaultEventSink()
        let events = pendingEvents
        pendingEvents.removeAll()
        persistPendingEventsLocked()
        eventLock.unlock()

        for event in events {
            guard let data = event.data else { continue }
            DispatchQueue.main.async {
                sink(data)
            }
        }
        logger.notice("[XHBR-CHANGE] files pending flushed=\(events.count)")
    }

    private func defaultEventSink() -> (Data) -> Void {
        { data in
            guard let json = String(data: data, encoding: .utf8) else { return }
            XingheBLE.shared.notifyControlEvent(json)
        }
    }

    private func persistPendingEventsLocked() {
        let data = try? JSONEncoder().encode(pendingEvents)
        UserDefaults.standard.set(data, forKey: pendingKey)
    }

    private func installWatchers(
        rootID: String,
        rootURL: URL,
        directories: [String]
    ) -> Set<String> {
        var keys = Set<String>()
        if let key = installWatcher(key: rootID + "|", url: rootURL) {
            keys.insert(key)
        }
        for relativePath in directories.sorted() {
            let url = rootURL.appendingPathComponent(relativePath, isDirectory: true)
            let key = rootID + "|" + relativePath
            if let installed = installWatcher(key: key, url: url) {
                keys.insert(installed)
            }
        }
        return keys
    }

    private func installWatcher(key: String, url: URL) -> String? {
        if watchers[key] != nil {
            return key
        }
        guard watchers.count < maxDirectoryWatchers else {
            logger.notice("[XHBR-CHANGE] watcher limit reached at \(self.maxDirectoryWatchers)")
            return nil
        }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: scanQueue
        )
        source.setEventHandler { [weak self] in
            self?.scanNow()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        watchers[key] = source
        return key
    }

    private func setAppActive(_ active: Bool) {
        eventLock.lock()
        appIsActive = active
        eventLock.unlock()
    }

    private func loadSnapshot() {
        guard let data = try? Data(contentsOf: snapshotURL),
              let decoded = try? JSONDecoder().decode(
                BridgeFilesSnapshot.self,
                from: data
              ) else {
            return
        }
        snapshot = decoded
    }

    private func saveSnapshot() {
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: snapshotURL, options: .atomic)
        } catch {
            logger.error(
                "[XHBR-CHANGE] files snapshot save failed \(String(describing: error), privacy: .public)"
            )
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - 文件互传页上的分布式文管入口

struct DistributedFilesCard: View {
    var onOpenSettings: (() -> Void)? = nil

    @StateObject private var server = FileBridgeServer.shared
    @ObservedObject private var store = FolderStore.shared
    @ObservedObject private var inbox = InboxStore.shared
    @ObservedObject private var router = URLRouter.shared
    @ObservedObject private var modules = ModuleManager.shared

    private var featureActive: Bool {
        modules.activeFeature == .files && modules.state.isRunning
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x2C6BFF))
                Text("分布式文管")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x111114))
                Spacer(minLength: 4)
                Circle()
                    .fill(server.running ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(server.running ? "在线" : (featureActive ? "未启动" : "未开启"))
                    .font(.system(size: 12))
                    .foregroundStyle(server.running ? Color.green : Color.orange)
            }

            Text(
                featureActive
                    ? "华为只能浏览你授权的文件夹和“星河共享”收件箱，不会看到整个“文件”App。授权一次会记住。"
                    : "先在右上角“…”控制中心开启“分布式文管”，18083 才会启动。"
            )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Text("\(store.roots.count) 个位置")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(hex: 0x2C6BFF))
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(server.localIP)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                if store.roots.count <= 1 {
                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("还没接 iCloud")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.orange)
                }
            }

            if !inbox.banner.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .font(.system(size: 11))
                    Text(inbox.banner)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Color(hex: 0x1F9D55))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(hex: 0x1F9D55).opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack(spacing: 10) {
                Button {
                    if featureActive {
                        router.showFileManager = true
                    } else {
                        onOpenSettings?()
                    }
                } label: {
                    Text(featureActive ? "管理华为可见文件夹" : "去开启")
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(Color(hex: 0x2C6BFF))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = pingAddress
                } label: {
                    Text("复制地址")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 92, height: 38)
                        .background(Color(hex: 0xE8F1FF))
                        .foregroundStyle(Color(hex: 0x2C6BFF))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 20)
        .sheet(isPresented: $router.showFileManager) {
            FileFolderManagerView()
                .presentationDragIndicator(.visible)
        }
    }

    private var pingAddress: String {
        "http://\(server.localIP):\(server.port)/v1/fs/ping?t=\(server.token)"
    }
}

// MARK: - 授权目录管理

struct FileFolderManagerView: View {
    @ObservedObject private var store = FolderStore.shared
    @ObservedObject private var changes = FileChangeMonitor.shared
    @StateObject private var server = FileBridgeServer.shared
    @ObservedObject private var inbox = InboxStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var pendingHint: String = "unknown"
    @State private var activeTip: String = ""
    @State private var checks: [String: RootCheck] = [:]
    @State private var errorMessage = ""
    @State private var showError = false
    @State private var justAdded = 0

    private var userRoots: [FileRoot] {
        store.roots.filter { !$0.builtin }
    }

    var body: some View {
        NavigationStack {
            List {
                visibilitySection
                serviceSection
                onboardingSection
                rootsSection
                inboxSection
                mountSection
            }
            .navigationTitle("分布式文管")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .alert("操作失败", isPresented: $showError) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
            .task { refreshChecks() }
            .onAppear {
                server.refreshRoots()
                refreshChecks()
            }
        }
    }

    // MARK: 服务

    private var visibilitySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 9) {
                Label("华为能看到什么", systemImage: "eye")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(hex: 0x111114))

                Text("只看到你在下面授权的文件夹，以及“星河共享”收件箱。iOS 不允许星河桥读取整个“文件”App，所以不需要、也不能一次把手机所有文件都暴露出去。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Label("已授权 \(userRoots.count) 个文件夹", systemImage: "folder.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color(hex: 0x2C6BFF))
                    Spacer()
                    Text(userRoots.isEmpty ? "华为当前只能看星河共享" : "华为可浏览这些文件夹内的全部内容")
                        .font(.caption2)
                        .foregroundStyle(userRoots.isEmpty ? Color.orange : Color(hex: 0x1F9D55))
                }

                VStack(spacing: 5) {
                    visibilityRow("星河共享/收件箱", "星河共享/收件箱")
                    visibilityRow("已索引文件", "\(changes.totalFiles) 个")
                    visibilityRow("最后同步", relativeTime(changes.lastScanAt))
                    visibilityRow("最近一轮事件", "\(changes.lastEventCount) 条")
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 4)
        } header: {
            Text("共享范围")
        }
    }

    private var serviceSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(server.running ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(server.status)
                    .font(.subheadline)
                Spacer()
                Text("端口 \(server.port)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Text(serverAddress)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Text(server.running ? "18083 运行中" : "18083 未监听")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(server.running ? Color.green : Color.orange)
                Button("复制连接地址") {
                    UIPasteboard.general.string = serverAddress
                }
                .buttonStyle(.bordered)
            }
        } header: {
            Text("文件服务")
        } footer: {
            Text("服务由控制中心的“分布式文管”功能管理。iPhone 需要保持星河桥在前台；切到后台后系统会挂起监听。")
        }
    }

    // MARK: 一次性引导

    private var onboardingSection: some View {
        Section {
            Button {
                pendingHint = "unknown"
                activeTip = "选择一个文件夹。授权后华为可以浏览该文件夹内的全部内容，不需要逐个文件选择。"
                showImporter = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color(hex: 0x2C6BFF))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("添加共享文件夹")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(userRoots.isEmpty
                             ? "选择 iPhone 上的一个文件夹授权给华为"
                             : "再授权一个文件夹给华为浏览")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
            }
            .buttonStyle(.plain)

            Text(userRoots.isEmpty
                 ? "还没有授权文件夹。先点上面的“添加共享文件夹”；授权一次后会长期记住。"
                 : "下面是快捷入口，和“添加共享文件夹”打开的是同一个系统文件夹选择器。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            ForEach(SuggestedLocation.all) { item in
                Button {
                    pendingHint = item.id
                    activeTip = item.tip
                    showImporter = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.icon)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Color(hex: 0x2C6BFF))
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("选择")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(hex: 0x2C6BFF))
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("添加共享文件夹")
        } footer: {
            Text(activeTip.isEmpty
                 ? "授权的是“文件夹”，不是单个文件。选好后会写成 security-scoped bookmark，重启 App 后自动恢复；该文件夹内的文件华为都能浏览。"
                 : activeTip)
        }
    }

    // MARK: 已授权目录

    private var rootsSection: some View {
        Section {
            ForEach(store.roots) { root in
                rootRow(root)
            }
        } header: {
            Text("华为可浏览的文件夹（\(store.roots.count)）")
        } footer: {
            Text("“星河共享”是 App 内置收件箱，始终可见。其它文件夹也必须由你亲自授权；iOS 不允许读取整个“文件”App。右侧“只读保护”打开后，华为只能浏览，不能上传、改名或删除；关闭则允许写入。")
        }
    }

    private func rootRow(_ root: FileRoot) -> some View {
        let check = checks[root.id]
        return HStack(spacing: 10) {
            Image(systemName: root.builtin ? "internaldrive" : hintIcon(root.hint))
                .foregroundStyle(root.readOnly ? Color.orange : Color(hex: 0x2C6BFF))
            VStack(alignment: .leading, spacing: 3) {
                Text(root.name)
                    .font(.subheadline)
                HStack(spacing: 5) {
                    Text(root.builtin ? "App 文档 · 自动创建" : hintLabel(root.hint))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let check = check, !check.ok {
                        Text("· \(check.message)")
                            .font(.caption)
                            .foregroundStyle(Color.orange)
                    } else if !root.builtin {
                        Text("· 华为可见")
                            .font(.caption)
                            .foregroundStyle(Color(hex: 0x1F9D55))
                    } else {
                        Text("· 华为始终可见")
                            .font(.caption)
                            .foregroundStyle(Color(hex: 0x1F9D55))
                    }
                }
            }
            Spacer()
            if !root.builtin {
                Text(root.readOnly ? "只读保护" : "允许写入")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(root.readOnly ? Color.orange : Color(hex: 0x1F9D55))
            }
            Toggle("", isOn: Binding(
                get: { root.readOnly },
                set: {
                    store.setReadOnly(id: root.id, readOnly: $0)
                    server.refreshRoots()
                }
            ))
            .labelsHidden()
            .disabled(root.builtin)
        }
        .swipeActions(edge: .trailing) {
            if !root.builtin {
                Button(role: .destructive) {
                    store.removeRoot(id: root.id)
                    checks[root.id] = nil
                    server.refreshRoots()
                    changes.scanNow()
                } label: {
                    Label("移除", systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .leading) {
            if !root.builtin {
                Button {
                    pendingHint = root.hint ?? "unknown"
                    activeTip = "重新选择同一个目录会覆盖旧授权，其它目录不受影响。"
                    showImporter = true
                } label: {
                    Label("重新授权", systemImage: "arrow.clockwise")
                }
                .tint(Color(hex: 0x2C6BFF))
            }
        }
    }

    // MARK: 收件箱

    private var inboxSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down")
                    .foregroundStyle(Color(hex: 0x2C6BFF))
                VStack(alignment: .leading, spacing: 3) {
                    Text("收件箱")
                        .font(.subheadline)
                    Text("其他 App 分享或「用星河桥打开」的文件会落到这里，华为端在「星河共享/收件箱」直接可见。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !inbox.banner.isEmpty {
                Text(inbox.banner)
                    .font(.caption)
                    .foregroundStyle(Color(hex: 0x1F9D55))
            }

            Button {
                UIPasteboard.general.string = "星河共享/收件箱"
            } label: {
                Label("复制收件箱路径", systemImage: "doc.on.doc")
            }

            Button {
                if let url = URL(string: "shareddocuments://") {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("打开「文件」App 查看星河桥", systemImage: "folder")
            }
        } header: {
            Text("接收文件")
        }
    }

    // MARK: 挂载华为手机

    private var mountSection: some View {
        Section {
            DisclosureGroup {
                HuaweiMountRow()
            } label: {
                Label("高级：反向共享（把华为文件挂到 iPhone）", systemImage: "arrow.left.arrow.right")
                    .font(.subheadline.weight(.medium))
            }
        } header: {
            Text("反向功能")
        } footer: {
            Text("这个功能是把华为文件给 iPhone 看，和上面“华为浏览 iPhone 文件”的方向相反。需要两台手机在同一热点、华为 App 保持前台；不开启也不影响华为浏览 iPhone。")
        }
    }

    // MARK: 动作

    private var serverAddress: String {
        "http://\(server.localIP):\(server.port)/v1/fs/ping?t=\(server.token)"
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            var added = 0
            var lastError: Error?
            for url in urls {
                do {
                    _ = try store.addFolder(url: url, hint: pendingHint)
                    added += 1
                } catch {
                    lastError = error
                }
            }
            server.refreshRoots()
            refreshChecks()
            changes.scanNow()
            justAdded = added
            if let lastError = lastError, added == 0 {
                errorMessage = lastError.localizedDescription
                showError = true
            } else if added > 0 {
                activeTip = "已加入 \(added) 个目录，已记住，下次不用再选。"
            }
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    private func refreshChecks() {
        var next: [String: RootCheck] = [:]
        for root in store.roots {
            next[root.id] = store.check(id: root.id)
        }
        checks = next
    }

    private func visibilityRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 华为挂载

private struct HuaweiMountRow: View {
    @State private var message: String = "正在检查…"
    @State private var address: String = HuaweiMountManager.shared.baseURL
    @State private var mounted: Bool = false
    @State private var busy: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .foregroundStyle(Color(hex: 0x2C6BFF))
                VStack(alignment: .leading, spacing: 3) {
                    Text("华为手机")
                        .font(.subheadline)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(mounted ? Color(hex: 0x1F9D55) : .secondary)
                }
                Spacer()
            }

            TextField(HuaweiMountManager.addressPlaceholder, text: $address)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .disabled(mounted)

            HStack(spacing: 10) {
                Button(mounted ? "刷新" : (busy ? "挂载中…" : "挂载到文件 App")) {
                    if mounted {
                        HuaweiMountManager.shared.signalRefresh()
                        HuaweiMountManager.shared.refresh {
                            message = $0
                            mounted = $0.hasPrefix("已挂载")
                            address = HuaweiMountManager.shared.baseURL
                        }
                    } else {
                        busy = true
                        HuaweiMountManager.shared.mount(baseURL: address) { ok, text in
                            busy = false
                            message = text
                            if ok { mounted = true }
                            address = HuaweiMountManager.shared.baseURL
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)

                if mounted {
                    Button("卸载") {
                        busy = true
                        HuaweiMountManager.shared.unmount { _, text in
                            busy = false
                            message = text
                            mounted = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(busy)
                }
            }
        }
        .task {
            HuaweiMountManager.shared.refresh { status in
                message = status
                mounted = status.hasPrefix("已挂载")
                address = HuaweiMountManager.shared.baseURL
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: HuaweiMountManager.endpointDidChange
            )
        ) { _ in
            address = HuaweiMountManager.shared.baseURL
            HuaweiMountManager.shared.refresh { status in
                message = status
                mounted = status.hasPrefix("已挂载")
            }
        }
    }
}

private extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}
