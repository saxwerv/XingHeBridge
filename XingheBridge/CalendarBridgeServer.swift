import Combine
import Foundation
import Network
import UIKit
import Darwin
import os

/// 华为端经局域网 HTTP 发来的日程请求。
private struct CalendarHTTPRequest {
    let method: String
    let path: String
    let route: String
    let query: [String: String]
    let headers: [String: String]
    var body: Data
}

/// 删除请求只需要一个 uid。
private struct CalendarDeleteRequest: Codable {
    let uid: String
}

private enum CalendarServerError: LocalizedError {
    case badRequest(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badRequest(let m): return m
        case .server(let m): return m
        }
    }
}

/// 本地 HTTP 服务：监听 18084，接收华为端 POST 的日程并用 EventKit 写入系统日历。
///
/// 路由：
/// - `GET  /v1/calendar/ping`             健康检查
/// - `POST /v1/calendar/event`            写入一条日程（JSON，见 CalendarEventPayload）
/// - `POST /v1/calendar/event/update`     按 uid 修改日程（body 需带 uid）
/// - `POST /v1/calendar/event/delete`     按 uid 删除日程（body: { uid }）
/// - `GET  /v1/calendar/events`           读取时间范围内的日程
/// - `GET  /v1/calendar/auth`             查询日历权限状态
///
/// 所有响应都是 JSON，格式 `{ok, message, ...}`；写入成功返回 200，权限/参数错误返回 4xx。
final class CalendarBridgeServer: ObservableObject {
    static let shared = CalendarBridgeServer()

    static let port: UInt16 = 18084

    @Published private(set) var running = false
    @Published private(set) var localIP: String = "-"
    @Published private(set) var status: String = "已停止"
    @Published private(set) var lastRequest: String = ""
    @Published private(set) var portReleased = true
    /// 收到的日程记录（最近 20 条），供功能页展示。
    @Published private(set) var recentEvents: [CalendarReceivedEvent] = []

    let token: String = "xhbr2026"

    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "Calendar")
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.example.xinghebridge.calendar")
    private let maxHeaderBytes = 32 * 1024
    private let maxBodyBytes = 256 * 1024

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var ipTask: Task<Void, Never>?
    private var starting = false
    /// 心跳恢复的防重入标记（lock 保护；调用方是 bleQueue 非主线程）。
    private var heartbeatRecovering = false
    /// "日程功能是否被用户开启"的持久标记（lock 保护）。
    /// 与 running 不同：挂起/被系统冻结时 running 可能为 true 也可能被重置，
    /// 但"用户开着这个功能"不变。心跳恢复只看它——开着就去恢复监听。
    private(set) var featureEnabled = false

    /// 用户停用/切换功能时由 ModuleManager 调用，标记此功能已关闭。
    func disableFeature() {
        lock.lock()
        featureEnabled = false
        lock.unlock()
    }

    private init() {}

    // MARK: - 启动 / 停止

    /// 由 ModuleManager 调用：请求日历权限 → 启动 18084 → 等 ready。
    func startFeature() async -> Bool {
        let state = await CalendarKitWriter.shared.requestAccess()
        guard state == .authorized || state == .limited else {
            setStatus(state == .denied
                ? "未授权：请在 设置 → 星河桥 里允许访问日历"
                : "未授权日历权限")
            return false
        }
        await start()
        for _ in 0..<50 {
            if running {
                lock.lock(); featureEnabled = true; lock.unlock()
                return true
            }
            if status.hasPrefix("启动失败") || status.hasPrefix("服务异常") { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let ok = running
        if ok {
            lock.lock(); featureEnabled = true; lock.unlock()
        }
        return ok
    }

    func start() async {
        lock.lock()
        let busy = (listener != nil) || starting
        if !busy { starting = true }
        lock.unlock()
        if busy { return }

        guard let nwPort = NWEndpoint.Port(rawValue: Self.port) else {
            lock.lock(); starting = false; lock.unlock()
            setStatus("端口无效")
            return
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
                    self.starting = false
                    self.lock.unlock()
                    let ip = self.currentIPAddress()
                    self.setState {
                        self.running = true
                        self.portReleased = false
                        self.localIP = ip
                        self.status = "监听中 · \(ip):\(Self.port)"
                    }
                    self.startIPLoop()
                    self.logger.notice("calendar listen port=\(Int(Self.port)) ip=\(ip, privacy: .public)")
                case .failed(let error):
                    self.lock.lock()
                    self.starting = false
                    self.listener = nil
                    self.lock.unlock()
                    self.stopIPLoop()
                    self.setState {
                        self.running = false
                        self.portReleased = true
                        self.status = "服务异常：\(error.localizedDescription)"
                    }
                case .cancelled:
                    self.lock.lock()
                    self.starting = false
                    self.lock.unlock()
                    self.stopIPLoop()
                    self.setState {
                        self.running = false
                        self.portReleased = true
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
            setState { self.localIP = ip }
        } catch {
            lock.lock()
            starting = false
            lock.unlock()
            setState {
                self.status = "启动失败：\(error.localizedDescription)"
                self.portReleased = true
            }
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
        }
        current?.newConnectionHandler = nil
        current?.cancel()
        for connection in open { connection.cancel() }
        stopIPLoop()
        setState {
            self.running = false
            self.status = "已停止"
            if current == nil {
                self.portReleased = true
            }
        }
    }

    /// 回前台后调用：先停掉（可能已被系统挂起的）监听，再重新启动。
    func restart() async {
        await stopAndWait()
        await startFeature()
    }

    /// BLE 心跳唤醒（后台）时调用：立刻重拉 18084 监听。
    /// 与 restart() 区别：用 NSLock 自己防重入（调用方是 bleQueue 的非主线程，不能碰
    /// ModuleManager 的 @MainActor 状态）；不用 stopAndWait 的长等待，改用短等待，
    /// 保证在后台唤醒的短窗口内能尽早把监听拉起来。
    func heartbeatRecover() async {
        lock.lock()
        if heartbeatRecovering {
            lock.unlock()
            return
        }
        heartbeatRecovering = true
        lock.unlock()
        defer {
            lock.lock()
            heartbeatRecovering = false
            lock.unlock()
        }
        await stopAndWaitShort()
        // 直接 start()（不调 startFeature）：心跳路径在后台非主线程上跑，
        // startFeature 里的 requestAccess 是 @MainActor 的，会 hop 到主线程而
        // 可能拿不到调度。权限已在前台开功能时授权过，这里只需把监听拉起来。
        await start()
    }

    /// 心跳路径用的短等待版本：端口释放最多等 ~0.4s（后台窗口有限，长等会白耗）。
    private func stopAndWaitShort() async {
        stop()
        for _ in 0..<10 {
            if portReleased { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    func stopAndWait() async {
        stop()
        for _ in 0..<60 {
            if portReleased { return }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        setStatus("端口 \(Self.port) 释放超时，请重试")
    }

    // MARK: - 连接处理

    private func handle(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.remove(connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
        Task { [weak self] in
            guard let self = self else { return }
            await self.serve(connection)
        }
    }

    private func remove(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private func serve(_ connection: NWConnection) async {
        defer {
            remove(connection)
            connection.cancel()
        }
        let head: Data
        do {
            head = try await readHead(connection)
        } catch {
            return
        }
        guard let headerEnd = head.range(of: Data("\r\n\r\n".utf8)) else {
            _ = await sendJSON(connection, code: 400, object: ["ok": false, "error": "bad request"])
            return
        }
        let headerData = Data(head[..<headerEnd.lowerBound])
        let initialBody = Data(head[headerEnd.upperBound...])

        var request: CalendarHTTPRequest
        do {
            request = try parseRequest(headerData, initialBody: initialBody)
        } catch {
            _ = await sendJSON(connection, code: 400, object: ["ok": false, "error": "bad request"])
            return
        }

        if let contentLength = Int(request.headers["content-length"] ?? ""),
           contentLength > request.body.count, contentLength <= maxBodyBytes {
            if let more = try? await readBody(connection, initial: request.body, total: contentLength) {
                request.body = more
            }
        }

        if request.method == "POST" && request.route == "/v1/calendar/event" {
            await handleEvent(request, connection: connection)
        } else if request.method == "POST" && request.route == "/v1/calendar/event/update" {
            await handleUpdate(request, connection: connection)
        } else if request.method == "POST" && request.route == "/v1/calendar/event/delete" {
            await handleDelete(request, connection: connection)
        } else {
            await respond(request, connection: connection)
        }
        await finish(connection)
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// 校验并写入一条日程。
    private func handleEvent(_ request: CalendarHTTPRequest, connection: NWConnection) async {
        do {
            let event = try JSONDecoder().decode(CalendarEventPayload.self, from: request.body)
            guard !event.title.isEmpty, !event.start.isEmpty, !event.end.isEmpty else {
                await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing title/start/end"])
                return
            }

            let result = await CalendarKitWriter.shared.write(event)
            let record = CalendarReceivedEvent(
                title: event.title,
                start: event.start,
                end: event.end,
                notes: event.notes ?? "",
                ok: result.ok,
                message: result.message,
                receivedAt: Date()
            )
            setState {
                self.recentEvents.insert(record, at: 0)
                if self.recentEvents.count > 20 {
                    self.recentEvents.removeLast(self.recentEvents.count - 20)
                }
                self.lastRequest = "POST /v1/calendar/event -> \(result.ok ? "200" : "500")"
            }

            if result.ok {
                await sendJSON(connection, code: 200, object: [
                    "ok": true,
                    "message": result.message,
                    "eventIdentifier": result.eventIdentifier ?? "",
                ])
            } else {
                await sendJSON(connection, code: 500, object: [
                    "ok": false,
                    "message": result.message,
                ])
            }
        } catch {
            let message = "解析日程 JSON 失败：\(error.localizedDescription)"
            setState { self.lastRequest = "POST /v1/calendar/event -> 400" }
            await sendJSON(connection, code: 400, object: [
                "ok": false,
                "error": message,
            ])
        }
    }

    /// 按 uid 修改一条日程。body 是 CalendarEventPayload（必须带 uid）。
    private func handleUpdate(_ request: CalendarHTTPRequest, connection: NWConnection) async {
        do {
            let payload = try JSONDecoder().decode(CalendarEventPayload.self, from: request.body)
            guard let uid = payload.uid, !uid.isEmpty else {
                await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing uid"])
                return
            }
            let result = await CalendarKitWriter.shared.update(uid: uid, payload)
            setState { self.lastRequest = "POST /v1/calendar/event/update -> \(result.ok ? "200" : "500")" }
            if result.ok {
                await sendJSON(connection, code: 200, object: [
                    "ok": true,
                    "message": result.message,
                    "eventIdentifier": result.eventIdentifier ?? uid,
                ])
            } else {
                await sendJSON(connection, code: 404, object: ["ok": false, "message": result.message])
            }
        } catch {
            let message = "解析修改请求失败：\(error.localizedDescription)"
            setState { self.lastRequest = "POST /v1/calendar/event/update -> 400" }
            await sendJSON(connection, code: 400, object: ["ok": false, "error": message])
        }
    }

    /// 按 uid 删除一条日程。body 是 { uid }。
    private func handleDelete(_ request: CalendarHTTPRequest, connection: NWConnection) async {
        do {
            let body = try JSONDecoder().decode(CalendarDeleteRequest.self, from: request.body)
            guard !body.uid.isEmpty else {
                await sendJSON(connection, code: 400, object: ["ok": false, "error": "missing uid"])
                return
            }
            let result = await CalendarKitWriter.shared.delete(uid: body.uid)
            setState { self.lastRequest = "POST /v1/calendar/event/delete -> \(result.ok ? "200" : "500")" }
            if result.ok {
                await sendJSON(connection, code: 200, object: ["ok": true, "message": result.message])
            } else {
                await sendJSON(connection, code: 404, object: ["ok": false, "message": result.message])
            }
        } catch {
            let message = "解析删除请求失败：\(error.localizedDescription)"
            setState { self.lastRequest = "POST /v1/calendar/event/delete -> 400" }
            await sendJSON(connection, code: 400, object: ["ok": false, "error": message])
        }
    }

    /// 读取本机日历在时间范围内的日程。
    /// Query: from=<ISO8601> & to=<ISO8601>（不传则默认今天 00:00 到 23:59:59）
    private func handleRead(_ request: CalendarHTTPRequest, connection: NWConnection) async {
        let from = CalendarKitWriter.parseISO8601(request.query["from"] ?? "")
            ?? CalendarBridgeServer.dayStart(Date())
        let to = CalendarKitWriter.parseISO8601(request.query["to"] ?? "")
            ?? CalendarBridgeServer.dayEnd(Date())
        let result = await CalendarKitWriter.shared.readEvents(from: from, to: to)
        setState { self.lastRequest = "GET /v1/calendar/events -> \(result.ok ? "200" : "500")" }
        if result.ok {
            let items = result.events.map { ev -> [String: Any] in
                [
                    "uid": ev.uid,
                    "title": ev.title,
                    "start": ev.start,
                    "end": ev.end,
                    "location": ev.location,
                    "notes": ev.notes,
                    "calendar": ev.calendar,
                    "reminderMinutes": ev.reminderMinutes,
                    "recurrence": ev.recurrence,
                ]
            }
            await sendJSON(connection, code: 200, object: [
                "ok": true,
                "message": result.message,
                "events": items,
            ])
        } else {
            await sendJSON(connection, code: 500, object: [
                "ok": false,
                "message": result.message,
            ])
        }
    }

    private static func dayStart(_ now: Date) -> Date {
        let cal = Calendar.current
        return cal.startOfDay(for: now)
    }

    private static func dayEnd(_ now: Date) -> Date {
        let cal = Calendar.current
        let start = cal.startOfDay(for: now)
        return cal.date(byAdding: .day, value: 1, to: start) ?? now
    }

    private func respond(_ request: CalendarHTTPRequest, connection: NWConnection) async {
        switch request.route {
        case "/v1/calendar/ping":
            await sendJSON(connection, code: 200, object: [
                "ok": true,
                "service": "calendar",
                "port": Int(Self.port),
            ])
        case "/v1/calendar/auth":
            let state = CalendarKitWriter.shared.currentAuthState()
            await sendJSON(connection, code: 200, object: [
                "ok": true,
                "authState": CalendarBridgeServer.authStateText(state),
            ])
        case "/v1/calendar/events":
            await handleRead(request, connection: connection)
        default:
            await sendJSON(connection, code: 404, object: ["ok": false, "error": "not found"])
        }
        setState { self.lastRequest = "\(request.method) \(request.route)" }
    }

    // MARK: - HTTP 解析 / 发送

    private func readHead(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receiveHead(connection, buffer: Data(), continuation: continuation)
        }
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data, continuation: CheckedContinuation<Data, Error>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                continuation.resume(throwing: CalendarServerError.server("released"))
                return
            }
            var combined = buffer
            if let data, !data.isEmpty { combined.append(data) }
            if combined.range(of: Data("\r\n\r\n".utf8)) != nil {
                continuation.resume(returning: combined)
                return
            }
            if combined.count > self.maxHeaderBytes {
                continuation.resume(throwing: CalendarServerError.badRequest("header too large"))
                return
            }
            if let error {
                continuation.resume(throwing: error)
                return
            }
            if isComplete {
                continuation.resume(throwing: CalendarServerError.badRequest("connection closed"))
                return
            }
            self.receiveHead(connection, buffer: combined, continuation: continuation)
        }
    }

    private func readBody(_ connection: NWConnection, initial: Data, total: Int) async throws -> Data {
        var buffer = initial
        while buffer.count < total {
            let chunk = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            if chunk.isEmpty { break }
            buffer.append(chunk)
        }
        return Data(buffer.prefix(total))
    }

    private func parseRequest(_ head: Data, initialBody: Data = Data()) throws -> CalendarHTTPRequest {
        guard let text = String(data: head, encoding: .utf8) else {
            throw CalendarServerError.badRequest("bad encoding")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw CalendarServerError.badRequest("empty request")
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            throw CalendarServerError.badRequest("bad request line")
        }
        let method = parts[0].uppercased()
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
        for pair in queryText.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv.first else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let rawValue = kv.count > 1 ? String(kv[1]) : ""
            let value = rawValue.removingPercentEncoding ?? rawValue
            if !key.isEmpty { query[key] = value }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = value }
        }
        return CalendarHTTPRequest(
            method: method,
            path: target,
            route: route,
            query: query,
            headers: headers,
            body: initialBody
        )
    }

    private func sendJSON(_ connection: NWConnection, code: Int, object: [String: Any], headers: [String: String] = [:]) async -> Int {
        do {
            let body = try JSONSerialization.data(withJSONObject: object, options: [])
            var merged = headers
            merged["Content-Type"] = "application/json; charset=utf-8"
            merged["Content-Length"] = "\(body.count)"
            try await sendHead(connection, code: code, headers: merged)
            try await sendBody(connection, body)
        } catch {
            logger.error("send json failed \(String(describing: error), privacy: .public)")
        }
        return code
    }

    private func sendHead(_ connection: NWConnection, code: Int, headers: [String: String]) async throws {
        var merged = headers
        merged["Connection"] = "close"
        merged["Access-Control-Allow-Origin"] = "*"
        merged["Cache-Control"] = "no-store"
        merged["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
        merged["Access-Control-Allow-Headers"] = "Content-Type"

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
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func finish(_ connection: NWConnection) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = DispatchSemaphore(value: 1)
            var resumed = false
            let tryResume: () -> Void = {
                gate.wait()
                let first = !resumed
                resumed = true
                gate.signal()
                if first {
                    continuation.resume()
                }
            }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                tryResume()
            })
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                tryResume()
            }
        }
    }

    // MARK: - IP 与状态

    private func startIPLoop() {
        stopIPLoop()
        ipTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self = self, self.running else { return }
                let ip = self.currentIPAddress()
                self.setState {
                    if self.localIP != ip { self.localIP = ip }
                }
            }
        }
    }

    private func stopIPLoop() {
        ipTask?.cancel()
        ipTask = nil
    }

    func currentIPAddress() -> String {
        var firstCandidate: String?
        var wifiCandidate: String?
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let head = pointer else { return "-" }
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
                    if let namePointer = entry.ifa_name { name = String(cString: namePointer) }
                    if !ip.isEmpty, ip != "127.0.0.1", !ip.hasPrefix("169.254.") {
                        if name == "en0" { return ip }
                        if wifiCandidate == nil, name.hasPrefix("en") || name.hasPrefix("bridge") {
                            wifiCandidate = ip
                        }
                        if firstCandidate == nil { firstCandidate = ip }
                    }
                }
            }
            cursor = entry.ifa_next
        }
        return wifiCandidate ?? firstCandidate ?? "-"
    }

    private func setState(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func setStatus(_ text: String) {
        setState { self.status = text }
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }

    static func authStateText(_ state: CalendarKitWriter.AuthState) -> String {
        switch state {
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .denied: return "denied"
        case .notDetermined: return "notDetermined"
        case .unavailable: return "unavailable"
        }
    }
}

/// 功能页展示用的已收到日程记录。
struct CalendarReceivedEvent: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let start: String
    let end: String
    let notes: String
    let ok: Bool
    let message: String
    let receivedAt: Date
}
