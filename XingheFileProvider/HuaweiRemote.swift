import Foundation
import FileProvider
import UniformTypeIdentifiers
import os

/// 与主 App 共享的配置（App Group）。
enum HuaweiConfig {
    static let appGroup = "group.nz.zheha.poki.33M6VVVWZ5"

    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }

    static var baseURL: String {
        // The host app writes this from the BLE endpoint. Do not guess a
        // hotspot gateway here: a stale gateway can make an unmounted service
        // look reachable while the real 18085 server is offline.
        var raw = defaults.string(forKey: "huaweiFileBaseURL") ?? ""
        // The Huawei file service moved off 18082 because clipboard owns it.
        if raw.contains(":18082") {
            raw = raw.replacingOccurrences(of: ":18082", with: ":18085")
            defaults.set(raw, forKey: "huaweiFileBaseURL")
        }
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    static var rootID: String {
        defaults.string(forKey: "huaweiFileRoot") ?? "shared"
    }

    static var token: String {
        defaults.string(forKey: "huaweiFileToken") ?? "xhbr2026"
    }
}

// MARK: - HTTP

struct HuaweiReply {
    let status: Int
    let data: Data

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    var ok: Bool { (json["ok"] as? Bool) ?? (200..<300).contains(status) }
    var code: String { json["code"] as? String ?? "" }
    var message: String { json["error"] as? String ?? "HTTP \(status)" }
}

/// 阻塞式 HTTP 客户端。FileProvider 的回调都在后台队列上，这里用信号量把
/// `URLSession` 的异步回调收敛成同步调用，避免回调地狱。
struct HuaweiClient {
    let logger = Logger(subsystem: "com.example.xinghebridge.fileprovider", category: "Remote")

    func url(_ path: String, _ query: [String: String]) -> URL? {
        guard var components = URLComponents(string: HuaweiConfig.baseURL + path) else { return nil }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "t", value: HuaweiConfig.token))
        for (key, value) in query {
            items.append(URLQueryItem(name: key, value: value))
        }
        items.append(URLQueryItem(name: "root", value: HuaweiConfig.rootID))
        components.queryItems = items
        return components.url
    }

    func get(_ path: String, _ query: [String: String] = [:], timeout: TimeInterval = 15) -> HuaweiReply? {
        guard let target = url(path, query) else { return nil }
        var request = URLRequest(url: target)
        request.timeoutInterval = timeout
        return perform(request)
    }

    func post(_ path: String, _ query: [String: String] = [:], timeout: TimeInterval = 15) -> HuaweiReply? {
        guard let target = url(path, query) else { return nil }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        return perform(request)
    }

    /// 上传一个本地文件（可分段）。
    func put(path: String, query: [String: String], fileURL: URL, timeout: TimeInterval = 120) -> HuaweiReply? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let number = attributes[.size] as? NSNumber else { return nil }
        let total = number.intValue
        let chunk = 1 << 20
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        var offset = 0
        var last: HuaweiReply?
        if total == 0 {
            var emptyQuery = query
            emptyQuery["offset"] = "0"
            emptyQuery["total"] = "0"
            guard let emptyTarget = url(path, emptyQuery) else { return nil }
            var request = URLRequest(url: emptyTarget)
            request.httpMethod = "PUT"
            request.timeoutInterval = timeout
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue("0", forHTTPHeaderField: "Content-Length")
            request.httpBody = Data()
            return perform(request)
        }
        while offset < total {
            let want = min(chunk, total - offset)
            let data = (try? handle.read(upToCount: want)) ?? Data()
            if data.isEmpty { break }
            var chunkQuery = query
            chunkQuery["offset"] = "\(offset)"
            chunkQuery["total"] = "\(total)"
            guard let chunkTarget = url(path, chunkQuery) else { return nil }
            var request = URLRequest(url: chunkTarget)
            request.httpMethod = "PUT"
            request.timeoutInterval = timeout
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
            request.httpBody = data
            guard let reply = perform(request) else { return nil }
            last = reply
            if !reply.ok { return reply }
            offset += data.count
        }
        return last
    }

    /// 大文件走 downloadTask，避免把内容塞进扩展的内存。
    func download(path: String, query: [String: String], to destination: URL, timeout: TimeInterval = 180) -> (HuaweiReply?, Error?) {
        guard let target = url(path, query) else {
            return (nil, Self.error(.noSuchItem))
        }
        var request = URLRequest(url: target)
        request.timeoutInterval = timeout
        let semaphore = DispatchSemaphore(value: 0)
        var resultReply: HuaweiReply?
        var resultError: Error?
        let task = URLSession.shared.downloadTask(with: request) { temp, response, error in
            defer { semaphore.signal() }
            if let error = error {
                resultError = error
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let temp = temp else {
                resultError = Self.error(.noSuchItem)
                return
            }
            if !(200..<300).contains(status) {
                let body = (try? Data(contentsOf: temp)) ?? Data()
                resultReply = HuaweiReply(status: status, data: body)
                resultError = Self.error(.serverUnreachable)
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: temp, to: destination)
                resultReply = HuaweiReply(status: status, data: Data())
            } catch {
                resultError = error
            }
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 5) == .timedOut {
            task.cancel()
            return (nil, Self.error(.serverUnreachable))
        }
        return (resultReply, resultError)
    }

    static func error(_ code: NSFileProviderError.Code) -> NSError {
        NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: nil)
    }

    private func perform(_ request: URLRequest) -> HuaweiReply? {
        let semaphore = DispatchSemaphore(value: 0)
        var reply: HuaweiReply?
        var failure: Error?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error = error {
                failure = error
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            reply = HuaweiReply(status: status, data: data ?? Data())
        }
        task.resume()
        if semaphore.wait(timeout: .now() + request.timeoutInterval + 5) == .timedOut {
            task.cancel()
            logger.error("[XHBR-FP] timeout \(request.url?.path ?? "-", privacy: .public)")
            return nil
        }
        if let failure = failure {
            logger.error("[XHBR-FP] transport \(String(describing: failure), privacy: .public)")
            return nil
        }
        return reply
    }
}

// MARK: - 条目标识

enum HuaweiPath {
    static func identifier(for path: String) -> NSFileProviderItemIdentifier {
        if path.isEmpty { return .rootContainer }
        let encoded = Data(path.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return NSFileProviderItemIdentifier("p." + encoded)
    }

    static func path(for identifier: NSFileProviderItemIdentifier) -> String? {
        if identifier == .rootContainer { return "" }
        let raw = identifier.rawValue
        guard raw.hasPrefix("p.") else { return nil }
        var base64 = String(raw.dropFirst(2))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let path = String(data: data, encoding: .utf8) else { return nil }
        return path
    }

    static func parent(for path: String) -> NSFileProviderItemIdentifier {
        guard path.contains("/") else { return .rootContainer }
        let parent = (path as NSString).deletingLastPathComponent
        return identifier(for: parent)
    }
}

// MARK: - 条目

final class HuaweiItem: NSObject, NSFileProviderItem {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date
    let kind: String
    let ext: String

    var itemIdentifier: NSFileProviderItemIdentifier { HuaweiPath.identifier(for: path) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { HuaweiPath.parent(for: path) }
    var filename: String { name }
    var contentType: UTType {
        if isDirectory { return .folder }
        return UTType(filenameExtension: ext) ?? .data
    }
    var typeIdentifier: String { contentType.identifier }
    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: size) }
    var creationDate: Date? { modified }
    var contentModificationDate: Date? { modified }
    var itemVersion: NSFileProviderItemVersion {
        let content = Data("\(kind)-\(size)-\(Int(modified.timeIntervalSince1970))".utf8)
        let meta = Data("\(Int(modified.timeIntervalSince1970))".utf8)
        return NSFileProviderItemVersion(contentVersion: content, metadataVersion: meta)
    }
    var capabilities: NSFileProviderItemCapabilities {
        if isDirectory {
            return [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems,
                    .allowsDeleting, .allowsRenaming]
        }
        return [.allowsReading, .allowsWriting, .allowsDeleting, .allowsRenaming]
    }
    var isDownloaded: Bool { true }
    var isMostRecentVersionDownloaded: Bool { true }
    var isUploaded: Bool { true }

    init(path: String, name: String, isDirectory: Bool, size: Int64, modified: Date, kind: String, ext: String) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.kind = kind
        self.ext = ext
        super.init()
    }

    static func root() -> HuaweiItem {
        HuaweiItem(path: "", name: "华为手机", isDirectory: true, size: 0,
                   modified: Date(), kind: "dir", ext: "")
    }

    init(json: [String: Any], parentPath: String) {
        let rawName = json["name"] as? String ?? "未命名"
        let isDir = json["isDir"] as? Bool ?? false
        self.name = rawName
        self.isDirectory = isDir
        self.size = Int64((json["size"] as? NSNumber)?.int64Value ?? 0)
        let millis = (json["mtime"] as? NSNumber)?.doubleValue ?? 0
        self.modified = Date(timeIntervalSince1970: millis / 1000)
        self.kind = json["kind"] as? String ?? (isDir ? "dir" : "file")
        self.ext = json["ext"] as? String ?? ""
        let relative = parentPath.isEmpty ? rawName : parentPath + "/" + rawName
        self.path = relative
        super.init()
    }
}
