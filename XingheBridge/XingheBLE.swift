import Combine
import CoreBluetooth
import Foundation
import UIKit
import os

// 星河桥 advertises a writable characteristic; the HarmonyOS phone is the central.
// A 5-byte write (0x01 + LE uint32 sequence) raises the local notification.
final class XingheBLE: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    static let shared = XingheBLE()

    @Published private(set) var status = "蓝牙未启动"
    @Published private(set) var ready = false
    @Published private(set) var started = false
    @Published private(set) var connectedCount: Int = 0
    var onInvite: ((UInt32, Date) -> Void)?
    var onHeartbeat: (() -> Void)?
    var onClipboardSyncRequest: ((UInt32, Date) -> Void)?
    var onHuaweiContentPush: ((String, String, String, String) -> Void)?
    /// 收到华为 0x40 日程命令帧（17~137 字节）时回调，交给 CalendarBleCommandHandler。
    var onCalendarCommand: ((Data) -> Void)?

    private let serviceID = CBUUID(string: "7F1B3400-C7DA-40FF-83DC-8D72E32F8870")
    private let inviteID = CBUUID(string: "7F1B3401-C7DA-40FF-83DC-8D72E32F8870")
    private let restoreIdentifier = "com.example.xinghebridge.ble-peripheral"
    private let logger = Logger(subsystem: "com.example.xinghebridge", category: "BLE")
    private let bleQueue = DispatchQueue(
        label: "com.example.xinghebridge.ble-peripheral"
    )
    private var manager: CBPeripheralManager?
    private var inviteCharacteristic: CBMutableCharacteristic?
    private var lastSequence: UInt32?
    private var lastInviteTime: TimeInterval?
    private var heartbeatCount: Int = 0
    private var lastHeartbeatAt: Date?
    private var pendingClipboardFrame: Data?
    private var pendingControlFrame: Data?
    private var lastSyncRequestSequence: UInt32?
    private var lastSyncRequestTime: TimeInterval?
    /// 最近一次心跳距今的秒数，用于判断链路是否还在保活
    @Published private(set) var heartbeatAge: Int = -1

    func start() {
        guard !started else { return }
        started = true
        status = "正在启动蓝牙广播"
        logger.notice("peripheral start requested")
        Stage0Diagnostics.log(
            "peripheral_start process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
        manager = CBPeripheralManager(
            delegate: self,
            queue: bleQueue,
            options: [CBPeripheralManagerOptionRestoreIdentifierKey: restoreIdentifier]
        )
    }

    func stop() {
        guard started else { return }
        started = false
        logger.notice("peripheral stop requested")
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager = nil
        inviteCharacteristic = nil
        connectedCount = 0
        ready = false
        status = "蓝牙已停止"
    }

    /// 用户点“我要发送”时的配对请求。
    /// 本机是 BLE peripheral，华为手机是 central，只有“写入”方向的数据通道，
    /// 没有可靠的“下发”通道，所以这里只更新状态，不伪造发送成功。
    func sendInviteIfPossible() {
        guard started else {
            status = "蓝牙未启动，请先开启蓝牙接收"
            logger.notice("invite request ignored: peripheral not started")
            return
        }
        status = "已发出配对请求"
        logger.notice("invite request prepared, connected=\(self.connectedCount)")
    }

    /// 发送一个不含正文的剪贴板事件帧。
    ///
    /// 帧格式（14 字节）：
    /// `0x10 | flags | epoch(4, LE) | cursor(8, LE)`
    /// 华为收到后按 epoch/cursor 去 relay 拉取正文。
    func notifyClipboard(epoch: UInt32, cursor: UInt64, isOTP: Bool, direct: Bool) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            logger.notice("clipboard notify skipped: peripheral not ready")
            return
        }

        var flags: UInt8 = isOTP ? 0x01 : 0x00
        if direct {
            flags |= 0x02
        }
        var frame = Data([0x10, flags])
        var epochValue = epoch.littleEndian
        var cursorValue = cursor.littleEndian
        withUnsafeBytes(of: &epochValue) {
            frame.append(contentsOf: $0)
        }
        withUnsafeBytes(of: &cursorValue) {
            frame.append(contentsOf: $0)
        }

        let sent = peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: nil
        )
        if !sent {
            pendingClipboardFrame = frame
            logger.notice("clipboard notify queued cursor=\(cursor)")
        } else {
            pendingClipboardFrame = nil
            logger.notice("clipboard notify sent cursor=\(cursor)")
        }
    }

    /// Tell the Huawei central that the continuity HTTP listener is ready.
    /// The central uses this short BLE frame to probe immediately instead of
    /// waiting for its next 12-second retry.
    func notifyContinuityReady() {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            return
        }
        let sent = peripheral.updateValue(
            Data([0x03, 0x00, 0x00, 0x00, 0x00]),
            for: characteristic,
            onSubscribedCentrals: nil
        )
        logger.notice("continuity ready notify sent=\(sent)")
    }

    /// Sends a compact JSON control event (gallery/files change) to the
    /// Huawei central. Frame format: 0x20 + UTF-8 JSON.
    func notifyControlEvent(_ json: String) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            logger.notice("control event skipped: peripheral not ready")
            return
        }
        var frame = Data([0x20])
        frame.append(contentsOf: Data(json.utf8))
        guard frame.count <= 180 else {
            logger.notice("control event too large bytes=\(frame.count)")
            return
        }
        let sent = peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: nil
        )
        if sent {
            pendingControlFrame = nil
            logger.notice("control event sent bytes=\(frame.count)")
        } else {
            pendingControlFrame = frame
            logger.notice("control event queued bytes=\(frame.count)")
        }
    }

    /// 心跳 0x04 ACK：5 字节 = [0x04] + seq(u32 LE)。
    /// 华为 BleLinkService 每 1.5s 发 0x02 心跳并等 0x04 回执，6s 收不到就判链路
    /// 失效并断开重连（repairStaleLink）。此前 iOS 从未回过 0x04，导致华为侧周期性
    /// "蓝牙链路无响应"掉线。这里原样回传心跳的 seq。
    func notifyHeartbeatAck(seq: UInt32) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            return
        }
        var frame = Data([0x04])
        frame.append(contentsOf: withUnsafeBytes(of: seq.littleEndian) { Data($0) })
        _ = peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: nil
        )
    }

    /// 华为日程命令 0x31 ACK：5 字节 = [0x31] + requestId(u32 LE)。
    /// 与 HarmonyOS BleLinkService.handleContentAck 的重组方式严格一致。
    func notifyCalendarAck(requestId: UInt32) {
        guard let peripheral = manager, let characteristic = inviteCharacteristic else {
            logger.notice("calendar ack skipped: peripheral not ready")
            return
        }
        var frame = Data([0x31])
        frame.append(contentsOf: withUnsafeBytes(of: requestId.littleEndian) { Data($0) })
        let sent = peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: nil
        )
        logger.notice("calendar ack request=\(requestId) sent=\(sent)")
    }

    /// 日程写入结果走现有 0x20 控制帧（notifyControlEvent 自动加 0x20 前缀）。
    /// JSON 格式与 HarmonyOS CalendarResultFeed.ingestControlFrame 对齐。
    func notifyCalendarResult(requestId: UInt32, ok: Bool, detail: String) {
        let status = ok ? "success" : "failed"
        // detail 可能含引号/换行，做最小 JSON 转义，避免破坏帧。
        let safe = detail
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let json = "{\"type\":\"calendar.result\",\"requestId\":\(requestId),\"status\":\"\(status)\",\"detail\":\"\(safe)\"}"
        notifyControlEvent(json)
    }

    private func flushPendingClipboardFrame(_ peripheral: CBPeripheralManager) {
        guard let characteristic = inviteCharacteristic else { return }
        if let control = pendingControlFrame,
           peripheral.updateValue(
               control,
               for: characteristic,
               onSubscribedCentrals: nil
           ) {
            pendingControlFrame = nil
            logger.notice("pending control event flushed")
        }
        guard let frame = pendingClipboardFrame else { return }
        if peripheral.updateValue(
            frame,
            for: characteristic,
            onSubscribedCentrals: nil
        ) {
            pendingClipboardFrame = nil
            logger.notice("pending clipboard notify flushed")
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard started else { return }
        logger.notice("peripheral state=\(peripheral.state.rawValue)")
        Stage0Diagnostics.log(
            "peripheral_state state=\(peripheral.state.rawValue) " +
            "process=\(Stage0Diagnostics.processId)"
        )
        switch peripheral.state {
        case .poweredOn:
            if inviteCharacteristic != nil {
                startAdvertisingIfNeeded(peripheral)
            } else {
                publishService(peripheral)
            }
        case .poweredOff:
            fail("蓝牙已关闭")
        case .unauthorized:
            fail("蓝牙未授权")
        case .unsupported:
            fail("设备不支持蓝牙")
        default:
            fail("等待蓝牙")
        }
    }

    private func fail(_ text: String) {
        onMain {
            self.ready = false
            self.status = text
        }
    }

    /// CoreBluetooth callbacks can run on `bleQueue` while the app is in the
    /// background. Publish UI state on the main queue without moving the
    /// notification/content-push path back onto the suspended main queue.
    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func publishService(_ peripheral: CBPeripheralManager) {
        let characteristic = CBMutableCharacteristic(
            type: inviteID,
            properties: [.read, .write, .writeWithoutResponse, .notify],
            value: nil,
            permissions: [.readable, .writeable]
        )
        let service = CBMutableService(type: serviceID, primary: true)
        service.characteristics = [characteristic]
        inviteCharacteristic = characteristic
        peripheral.removeAllServices()
        peripheral.add(service)
        onMain { self.status = "正在注册蓝牙服务" }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard started, service.uuid == serviceID else { return }
        if let error {
            logger.error("add service failed: \(error.localizedDescription, privacy: .public)")
            onMain { self.status = "蓝牙服务注册失败" }
            return
        }
        startAdvertisingIfNeeded(peripheral)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        let receivedAt = Date()
        logger.notice("write requests=\(requests.count)")
        // A successful GATT write proves a Huawei central is connected even if
        // the subscribe callback was lost across an app relaunch.
        if connectedCount == 0 {
            onMain {
                self.connectedCount = 1
                self.ready = true
                self.status = "华为手机已连接"
            }
        }
        for request in requests {
            if request.characteristic.properties.contains(.write) {
                peripheral.respond(to: request, withResult: .success)
            }
            guard request.characteristic.uuid == inviteID,
                  let data = request.value, !data.isEmpty else { continue }
            if data.count > 5, data.first == 0x7B {
                handleEndpointWrite(data)
                continue
            }
            if data.count > 1, data.first == 0x30 {
                handleContentPush(Data(data.dropFirst()))
                continue
            }
            // 0x40：华为日程命令帧（17~137 字节）。必须在 count==5 守卫之前
            // 拦截，否则会被当成非法帧丢弃——这正是此前日程一直未调通的根因。
            if data.count >= 17, data.first == 0x40 {
                onCalendarCommand?(data)
                continue
            }
            guard data.count == 5 else { continue }
            let bytes = [UInt8](data)

            // 0x02：心跳帧。唤醒进程并回 0x04 ACK；华为靠 0x04 续命，6s 收不到
            // 会判定链路失效并断开重连（所以必须回）。
            if bytes[0] == 2 {
                heartbeatCount += 1
                lastHeartbeatAt = Date()
                let seq = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                    (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
                notifyHeartbeatAck(seq: seq)
                if heartbeatCount == 1 || heartbeatCount % 20 == 0 {
                    logger.notice("[XHBR] heartbeat count=\(self.heartbeatCount)")
                }
                setHeartbeatAge(0)
                onHeartbeat?()
                continue
            }

            // 0x11：华为请求 iPhone 读取当前剪贴板。星河桥在后台无法可靠地
            // 直接读 UIPasteboard，因此这里只投递一条本地通知，让用户配置的
            // Shortcuts 通知自动化去读取剪贴板并回传。
            if bytes[0] == 0x11 {
                let nonce = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                    (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
                let now = ProcessInfo.processInfo.systemUptime
                if nonce == lastSyncRequestSequence,
                   let lastSyncRequestTime,
                   now - lastSyncRequestTime < 1.5 {
                    logger.notice("clipboard sync request ignored duplicate nonce=\(nonce)")
                    continue
                }
                lastSyncRequestSequence = nonce
                lastSyncRequestTime = now
                logger.notice("[XHBR] clipboard sync request nonce=\(nonce)")
                Stage0Diagnostics.log(
                    "clipboard_sync_request nonce=\(nonce) " +
                    "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                    "process=\(Stage0Diagnostics.processId) " +
                    "app_state=\(Stage0Diagnostics.applicationState())"
                )
                onMain { self.status = "收到剪贴板同步请求" }
                onClipboardSyncRequest?(nonce, receivedAt)
                continue
            }

            guard bytes[0] == 1 else { continue }
            let sequence = UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) |
                (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)
            guard sequence != 0, sequence != lastSequence else { continue }
            let now = ProcessInfo.processInfo.systemUptime
            if let lastInviteTime, now - lastInviteTime < 1 { continue }
            lastSequence = sequence
            lastInviteTime = now
            // 高位为 1 的 0x01 是旧版兼容的剪贴板同步请求：
            // build 54 会把它当普通邀请弹通知，新版本则走专用文案。
            if sequence & 0x80000000 != 0 {
                logger.notice("[XHBR] clipboard sync legacy invite seq=\(sequence)")
                Stage0Diagnostics.log(
                    "clipboard_sync_legacy_invite seq=\(sequence) " +
                    "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                    "process=\(Stage0Diagnostics.processId) " +
                    "app_state=\(Stage0Diagnostics.applicationState())"
                )
                onMain { self.status = "收到剪贴板同步请求" }
                onClipboardSyncRequest?(sequence, receivedAt)
                continue
            }
            logger.notice("invite frame received sequence=\(sequence)")
            Stage0Diagnostics.log(
                "write_received seq=\(sequence) " +
                "received_at_ms=\(Stage0Diagnostics.unixMilliseconds(receivedAt)) " +
                "process=\(Stage0Diagnostics.processId) " +
                "app_state=\(Stage0Diagnostics.applicationState())"
            )
            onMain { self.status = "已收到蓝牙邀请" }
            onInvite?(sequence, receivedAt)
        }
    }

    private func endpointJSON() -> Data? {
        let currentIP = FileBridgeServer.shared.currentIPAddress()
        let payload: [String: Any] = [
            "ip": currentIP == "-" ? "" : currentIP,
            "continuityPort": Int(FileBridgeServer.continuityPort),
            "clipboardPort": Int(FileBridgeServer.clipboardPort),
            "galleryPort": Int(GalleryServer.shared.port),
            "filesPort": Int(FileBridgeServer.filesPort),
            "token": FileBridgeServer.shared.token,
            "deviceId": AppSettings.shared.deviceId,
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    /// 华为把当前局域网地址写回来，供分享扩展在直推/调试时使用。
    private func handleEndpointWrite(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              (dictionary["type"] as? String) == "huaweiEndpoint",
              let ip = (dictionary["ip"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty,
              let port = dictionary["port"] as? Int,
              port > 0,
              let token = (dictionary["token"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            logger.notice("huawei endpoint write ignored")
            return
        }
        let baseURL = "http://\(ip):\(port)"
        let advertisedFilesPort = dictionary["filesPort"] as? Int
        let filesPortCandidate = advertisedFilesPort ?? HuaweiMountManager.defaultFilesPort
        let filesPort = filesPortCandidate > 0 ? filesPortCandidate : HuaweiMountManager.defaultFilesPort
        let defaults = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        defaults.set(baseURL, forKey: ContinuitySettingsKey.directBaseURL)
        defaults.set(token, forKey: ContinuitySettingsKey.directToken)
        HuaweiMountManager.shared.updateEndpoint(
            host: ip,
            filesPort: filesPort,
            token: token
        )
        if let deviceId = (dictionary["deviceId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceId.isEmpty {
            defaults.set(deviceId, forKey: ContinuitySettingsKey.targetDeviceId)
        }
        logger.notice(
            "huawei endpoint stored base=\(baseURL, privacy: .public) filesPort=\(filesPort, privacy: .public)"
        )
    }

    /// Huawei -> iPhone URL/text push. Frame: 0x30 + UTF-8 JSON.
    private func handleContentPush(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload)
                as? [String: Any],
              (object["type"] as? String) == "continuity.push",
              let kind = object["kind"] as? String,
              let value = (object["value"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            logger.notice("content push ignored: invalid payload")
            return
        }
        let eventId = (object["eventId"] as? String) ?? UUID().uuidString
        let title = (object["title"] as? String) ?? "华为分享"
        let body = value
        let targetURL = kind == "text" ? "xinghebridge://open" : value
        logger.notice(
            "content push received kind=\(kind, privacy: .public) event=\(eventId, privacy: .public)"
        )
        onHuaweiContentPush?(eventId, title, body, targetURL)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == inviteID,
              let data = endpointJSON() else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        guard request.offset >= 0, request.offset <= data.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        let slice = data.subdata(in: request.offset..<data.count)
        request.value = slice
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushPendingClipboardFrame(peripheral)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        willRestoreState dict: [String: Any]
    ) {
        let keys = dict.keys.sorted().joined(separator: ",")
        Stage0Diagnostics.log(
            "peripheral_will_restore process=\(Stage0Diagnostics.processId) keys=\(keys)"
        )
        guard let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] else {
            return
        }
        for service in services where service.uuid == serviceID {
            if let characteristic = service.characteristics?.first(where: { $0.uuid == inviteID }),
               let mutableCharacteristic = characteristic as? CBMutableCharacteristic {
                inviteCharacteristic = mutableCharacteristic
                onMain {
                    self.ready = true
                    self.status = "已恢复蓝牙服务，等待华为手机"
                }
                Stage0Diagnostics.log("peripheral_restored_service char=\(inviteID.uuidString)")
            }
        }
    }

    private func setHeartbeatAge(_ value: Int) {
        if Thread.isMainThread {
            heartbeatAge = value
        } else {
            DispatchQueue.main.async { self.heartbeatAge = value }
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == inviteID else { return }
        connectedCount += 1
        onMain {
            self.ready = true
            self.status = "华为手机已连接"
        }
        logger.notice("central subscribed, connected=\(self.connectedCount)")
        flushPendingClipboardFrame(peripheral)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard characteristic.uuid == inviteID else { return }
        connectedCount = max(0, connectedCount - 1)
        if connectedCount == 0 {
            onMain { self.status = "已就绪，等待华为手机" }
        }
        logger.notice("central unsubscribed, connected=\(self.connectedCount)")
    }

    private func startAdvertisingIfNeeded(_ peripheral: CBPeripheralManager) {
        guard !peripheral.isAdvertising else {
            onMain {
                self.ready = true
                self.status = "已就绪，等待华为手机"
            }
            Stage0Diagnostics.log("advertising_already_active process=\(Stage0Diagnostics.processId)")
            return
        }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceID],
            CBAdvertisementDataLocalNameKey: "XHBR"
        ])
        logger.notice("advertising started")
        Stage0Diagnostics.log(
            "advertising_start process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
        onMain {
            self.ready = false
            self.status = "正在启动蓝牙广播"
        }
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager,
        error: Error?
    ) {
        guard started else { return }
        if let error {
            onMain {
                self.ready = false
                self.status = "蓝牙广播失败"
            }
            logger.error(
                "advertising failed: \(error.localizedDescription, privacy: .public)"
            )
            Stage0Diagnostics.log(
                "advertising_failed process=\(Stage0Diagnostics.processId) " +
                "error=\(error.localizedDescription)"
            )
            return
        }
        onMain {
            self.ready = true
            self.status = "已就绪，等待华为手机"
        }
        Stage0Diagnostics.log(
            "advertising_ok process=\(Stage0Diagnostics.processId) " +
            "app_state=\(Stage0Diagnostics.applicationState())"
        )
    }
}

enum Stage0Diagnostics {
    static let processId = String(UUID().uuidString.prefix(8))
    private static let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "Stage0"
    )

    static func log(_ message: String) {
        logger.notice("[STAGE0] \(message, privacy: .public)")
    }

    static func unixMilliseconds(_ date: Date = Date()) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func recordLaunch() {
        let defaults = UserDefaults.standard
        let count = defaults.integer(forKey: "stage0.launchCount") + 1
        defaults.set(count, forKey: "stage0.launchCount")
        defaults.set(Date().timeIntervalSince1970, forKey: "stage0.lastLaunchAt")
        log(
            "process_launch process=\(processId) count=\(count) " +
            "app_state=\(applicationState())"
        )
    }

    static func applicationState() -> String {
        // CoreBluetooth delivers background callbacks on `bleQueue`. Reading
        // UIApplication off the main thread is unsafe, so log the conservative
        // background state from the BLE queue.
        if !Thread.isMainThread {
            return "background"
        }
        switch UIApplication.shared.applicationState {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
}
