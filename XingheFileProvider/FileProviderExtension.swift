import Foundation
import FileProvider
import UniformTypeIdentifiers
import os

/// 「文件」App 里的「华为手机」位置。
///
/// 每个请求都转成一次华为端 18085 文件服务的 HTTP 调用；扩展不缓存文件树，
/// 所以华为端改了内容，下拉刷新就能看到。
class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let client = HuaweiClient()
    private let logger = Logger(subsystem: "com.example.xinghebridge.fileprovider", category: "Extension")
    private let work = DispatchQueue(label: "com.example.xinghebridge.fileprovider.work",
                                     qos: .userInitiated, attributes: .concurrent)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
        logger.notice("[XHBR-FP] init domain=\(domain.identifier.rawValue, privacy: .public) base=\(HuaweiConfig.baseURL, privacy: .public)")
    }

    func invalidate() {
        logger.notice("[XHBR-FP] invalidate")
    }

    // MARK: 单个条目

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        if identifier == .rootContainer {
            completionHandler(HuaweiItem.root(), nil)
            progress.completedUnitCount = 1
            return progress
        }
        guard let path = HuaweiPath.path(for: identifier) else {
            completionHandler(nil, HuaweiClient.error(.noSuchItem))
            progress.completedUnitCount = 1
            return progress
        }
        work.async {
            defer { progress.completedUnitCount = 1 }
            do {
                completionHandler(try self.stat(path: path), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
        return progress
    }

    private func stat(path: String) throws -> HuaweiItem {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let entries = try list(path: parent)
        guard let found = entries.first(where: { $0.filename == name }) else {
            throw HuaweiClient.error(.noSuchItem)
        }
        return found
    }

    // MARK: 下载

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let path = HuaweiPath.path(for: itemIdentifier), !path.isEmpty else {
            completionHandler(nil, nil, HuaweiClient.error(.noSuchItem))
            progress.completedUnitCount = 1
            return progress
        }
        work.async {
            defer { progress.completedUnitCount = 1 }
            do {
                let item = try self.stat(path: path)
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("xinghe-fp-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(item.filename)
                let (reply, error) = self.client.download(
                    path: "/v1/fs/content",
                    query: ["path": path],
                    to: destination
                )
                if let error = error {
                    self.logger.error("[XHBR-FP] fetch failed \(path, privacy: .public) \(String(describing: error), privacy: .public)")
                    completionHandler(nil, nil, self.map(reply, fallback: error))
                    return
                }
                completionHandler(destination, item, nil)
            } catch {
                completionHandler(nil, nil, error)
            }
        }
        return progress
    }

    // MARK: 新建

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        work.async {
            defer { progress.completedUnitCount = 1 }
            let parentPath = HuaweiPath.path(for: itemTemplate.parentItemIdentifier) ?? ""
            let target = parentPath.isEmpty ? itemTemplate.filename : parentPath + "/" + itemTemplate.filename
            let isFolder = itemTemplate.contentType == .folder
            if isFolder {
                guard let reply = self.client.post("/v1/fs/mkdir", ["path": target]), reply.ok else {
                    completionHandler(nil, [], false, self.map(nil, fallback: HuaweiClient.error(.serverUnreachable)))
                    return
                }
            } else {
                guard let contents = url else {
                    completionHandler(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError))
                    return
                }
                guard let reply = self.client.put(path: "/v1/fs/content", query: ["path": target], fileURL: contents), reply.ok else {
                    completionHandler(nil, [], false, self.map(nil, fallback: HuaweiClient.error(.serverUnreachable)))
                    return
                }
            }
            if let item = try? self.stat(path: target) {
                completionHandler(item, [], false, nil)
            } else {
                let fallback = HuaweiItem(
                    path: target,
                    name: itemTemplate.filename,
                    isDirectory: isFolder,
                    size: 0,
                    modified: Date(),
                    kind: isFolder ? "dir" : "file",
                    ext: (itemTemplate.filename as NSString).pathExtension.lowercased()
                )
                completionHandler(fallback, [], false, nil)
            }
        }
        return progress
    }

    // MARK: 修改

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let path = HuaweiPath.path(for: item.itemIdentifier), !path.isEmpty else {
            completionHandler(nil, [], false, HuaweiClient.error(.noSuchItem))
            progress.completedUnitCount = 1
            return progress
        }
        work.async {
            defer { progress.completedUnitCount = 1 }
            var failure: Error?

            if changedFields.contains(.filename) {
                if let reply = self.client.post("/v1/fs/rename", ["path": path, "name": item.filename]), !reply.ok {
                    failure = self.map(reply, fallback: HuaweiClient.error(.serverUnreachable))
                }
            }
            if let contents = newContents, failure == nil {
                if let reply = self.client.put(path: "/v1/fs/content", query: ["path": path], fileURL: contents), !reply.ok {
                    failure = self.map(reply, fallback: HuaweiClient.error(.serverUnreachable))
                }
            }
            if let failure = failure {
                completionHandler(nil, [], false, failure)
                return
            }
            let renamed: String
            if changedFields.contains(.filename) {
                let parent = (path as NSString).deletingLastPathComponent
                renamed = parent.isEmpty ? item.filename : parent + "/" + item.filename
            } else {
                renamed = path
            }
            if let updated = try? self.stat(path: renamed) {
                completionHandler(updated, [], false, nil)
            } else {
                completionHandler(item, [], false, nil)
            }
        }
        return progress
    }

    // MARK: 删除

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let path = HuaweiPath.path(for: identifier), !path.isEmpty else {
            completionHandler(HuaweiClient.error(.noSuchItem))
            progress.completedUnitCount = 1
            return progress
        }
        work.async {
            defer { progress.completedUnitCount = 1 }
            guard let reply = self.client.post("/v1/fs/delete", ["path": path]) else {
                completionHandler(HuaweiClient.error(.serverUnreachable))
                return
            }
            completionHandler(reply.ok ? nil : self.map(reply, fallback: HuaweiClient.error(.serverUnreachable)))
        }
        return progress
    }

    // MARK: 枚举

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet {
            return EmptyEnumerator()
        }
        return HuaweiEnumerator(container: containerItemIdentifier, client: client)
    }

    // MARK: 工具

    func list(path: String, limit total: Int = 1000) throws -> [HuaweiItem] {
        var offset = 0
        var items: [HuaweiItem] = []
        while offset < 5000 {
            guard let reply = client.get("/v1/fs/list", [
                "path": path,
                "offset": "\(offset)",
                "limit": "500"
            ]) else {
                throw HuaweiClient.error(.serverUnreachable)
            }
            guard reply.ok else { throw map(reply, fallback: HuaweiClient.error(.noSuchItem)) }
            let json = reply.json
            let entries = json["entries"] as? [[String: Any]] ?? []
            for entry in entries {
                items.append(HuaweiItem(json: entry, parentPath: path))
                if items.count >= total { return items }
            }
            let next = (json["nextOffset"] as? NSNumber)?.intValue ?? items.count
            if entries.isEmpty || next <= offset { break }
            offset = next
        }
        return items
    }

    private func map(_ reply: HuaweiReply?, fallback: Error) -> Error {
        guard let reply = reply else { return fallback }
        switch reply.code {
        case "not_found", "bad_path":
            return HuaweiClient.error(.noSuchItem)
        case "unauthorized":
            return HuaweiClient.error(.notAuthenticated)
        case "read_only", "forbidden":
            return HuaweiClient.error(.noSuchItem)
        default:
            return fallback
        }
    }
}

// MARK: - 枚举器

final class HuaweiEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let client: HuaweiClient
    private let logger = Logger(subsystem: "com.example.xinghebridge.fileprovider", category: "Enumerator")

    init(container: NSFileProviderItemIdentifier, client: HuaweiClient) {
        self.container = container
        self.client = client
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let path = HuaweiPath.path(for: container) ?? ""
        logger.notice("[XHBR-FP] enumerate path=\(path, privacy: .public)")
        guard let reply = client.get("/v1/fs/list", ["path": path, "offset": "0", "limit": "500"]) else {
            observer.finishEnumeratingWithError(HuaweiClient.error(.serverUnreachable))
            return
        }
        guard reply.ok else {
            observer.finishEnumeratingWithError(HuaweiClient.error(.noSuchItem))
            return
        }
        let entries = reply.json["entries"] as? [[String: Any]] ?? []
        let items = entries.map { HuaweiItem(json: $0, parentPath: path) }
        observer.didEnumerate(items)
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: Self.currentAnchor(), moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Self.currentAnchor())
    }

    static func currentAnchor() -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("\(Int(Date().timeIntervalSince1970))".utf8))
    }
}

final class EmptyEnumerator: NSObject, NSFileProviderEnumerator {
    func invalidate() {}
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }
}
