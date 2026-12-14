import Foundation
import UIKit
import Combine
import os

/// 外部链接（xinghebridge://files）驱动的界面跳转。
@MainActor
final class URLRouter: ObservableObject {
    static let shared = URLRouter()

    @Published var showFileManager = false

    func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "xinghebridge" else { return }
        switch (url.host ?? "").lowercased() {
        case "files", "filemanager":
            guard ModuleManager.shared.activeFeature == .files,
                  ModuleManager.shared.state.isRunning else {
                InboxStore.shared.announce("请先在控制中心开启“分布式文管”")
                return
            }
            showFileManager = true
        case "send-clipboard", "clipboard":
            guard ModuleManager.shared.clipboardFeatureActive else {
                InboxStore.shared.announce("请先在控制中心开启“剪贴板同步”")
                return
            }
            ClipboardSync.shared.sendCurrentClipboardNow()
        default:
            break
        }
    }
}

/// 收件箱状态，给界面做一次性提示。
@MainActor
final class InboxStore: ObservableObject {
    static let shared = InboxStore()

    @Published private(set) var banner: String = ""

    private var clearTask: Task<Void, Never>?

    func announce(_ text: String) {
        banner = text
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.banner = ""
        }
    }
}

/// 其他 App「用星河桥打开」或分享面板「拷贝到星河桥」时，把文件收进
/// `Documents/星河共享/收件箱`，华为端立刻就能在「星河共享」里看到。
enum InboxRouter {
    private static let logger = Logger(subsystem: "com.example.xinghebridge", category: "Inbox")

    static var inboxURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents
            .appendingPathComponent("星河共享", isDirectory: true)
            .appendingPathComponent("收件箱", isDirectory: true)
    }

    static func ensureInbox() {
        try? FileManager.default.createDirectory(at: inboxURL, withIntermediateDirectories: true)
        FileChangeMonitor.shared.start()
    }

    /// 系统把文件拷进 `Documents/Inbox` 时不会调用 openURL，兜底在启动时扫一遍。
    @MainActor
    static func drainSystemInbox() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let systemInbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: systemInbox,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ), !items.isEmpty else { return }
        handle(urls: items, moveOriginals: true)
    }

    @MainActor
    static func handle(urls: [URL], moveOriginals: Bool = false) {
        guard !urls.isEmpty else { return }
        ensureInbox()
        var imported: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let destination = copyIntoInbox(url, moveOriginals: moveOriginals) {
                imported.append(destination.lastPathComponent)
            }
        }
        guard !imported.isEmpty else { return }
        logger.notice("[XHBR-INBOX] imported \(imported.count, privacy: .public) files")
        FileBridgeServer.shared.refreshRoots()
        FileChangeMonitor.shared.scanNow()
        let names = imported.prefix(2).joined(separator: "、")
        let suffix = imported.count > 2 ? " 等 \(imported.count) 个文件" : ""
        InboxStore.shared.announce("已收到 \(names)\(suffix)，华为端刷新即可看到")
    }

    private static func copyIntoInbox(_ url: URL, moveOriginals: Bool) -> URL? {
        let name = url.lastPathComponent
        guard !name.isEmpty else { return nil }
        // 已经在共享目录里的不用再拷。
        if url.standardizedFileURL.path.hasPrefix(inboxURL.deletingLastPathComponent().path + "/") {
            return nil
        }
        let destination = uniqueDestination(for: name)
        do {
            if moveOriginals {
                try FileManager.default.moveItem(at: url, to: destination)
            } else {
                try FileManager.default.copyItem(at: url, to: destination)
            }
            return destination
        } catch {
            logger.error("[XHBR-INBOX] import failed \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private static func uniqueDestination(for name: String) -> URL {
        var candidate = inboxURL.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 2
        while true {
            let numbered = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = inboxURL.appendingPathComponent(numbered)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }
}
