import Foundation
import os

// MARK: - BLE 0x40 日程命令（协议 v1）
//
// 与华为 BLELive/entry/src/main/ets/BleLinkService.ets 的 writeCalendarCommand
// 帧布局严格对齐（小端）：
//   byte 0      : 0x40 frameType
//   byte 1      : 0x01 version
//   byte 2      : target (0=日历 1=提醒事项；本实现统一写为日历事件)
//   byte 3      : flags  (bit0=有提前提醒)
//   byte 4..7   : requestId u32 LE (1..0x7FFFFFFE)
//   byte 8..11  : startEpochSeconds u32 LE
//   byte 12..13 : durationMinutes u16 LE (1..1440)
//   byte 14..15 : alarmMinutesBefore u16 LE (0xFFFF=无提醒)
//   byte 16...  : title UTF-8 (1..120 bytes)
//
// 处理流程：
//   didReceiveWrite(0x40) -> 解析 -> 按 requestId 幂等
//   -> 先回 0x31 ACK（4 秒等确认用），再调 CalendarKitWriter 写 EventKit
//   -> 回 0x20 {"type":"calendar.result",...}。
//
// 幂等：同一 requestId 已成功写入过，重发只补 ACK + result，不重复建条目。

/// 一帧解析后的结果。
struct ParsedCalendarCommand {
    let requestId: UInt32
    let target: UInt8
    let title: String
    let startEpoch: UInt32
    let durationMinutes: UInt16
    /// nil 表示帧内为 0xFFFF（不提醒）。
    let alarmMinutes: UInt16?
}

/// 解析 0x40 帧；格式非法返回 nil。
private func parseCalendarCommand(_ data: Data) -> ParsedCalendarCommand? {
    let b = [UInt8](data)
    guard b.count >= 17, b[0] == 0x40, b[1] == 0x01 else { return nil }

    let requestId = UInt32(b[4]) | (UInt32(b[5]) << 8) |
        (UInt32(b[6]) << 16) | (UInt32(b[7]) << 24)
    guard requestId > 0, requestId <= 0x7FFFFFFE else { return nil }

    let start = UInt32(b[8]) | (UInt32(b[9]) << 8) |
        (UInt32(b[10]) << 16) | (UInt32(b[11]) << 24)
    guard start > 0 else { return nil }

    let duration = UInt16(b[12]) | (UInt16(b[13]) << 8)
    guard duration >= 1, duration <= 1440 else { return nil }

    let alarmRaw = UInt16(b[14]) | (UInt16(b[15]) << 8)
    let alarm: UInt16? = alarmRaw == 0xFFFF ? nil : alarmRaw
    if let minutes = alarm, minutes > 10080 { return nil }

    let target = b[2]
    guard target == 0 || target == 1 else { return nil }

    let title = String(decoding: b[16...], as: UTF8.self)
        .trimmingCharacters(in: .controlCharacters)
    guard !title.isEmpty else { return nil }

    return ParsedCalendarCommand(
        requestId: requestId,
        target: target,
        title: title,
        startEpoch: start,
        durationMinutes: duration,
        alarmMinutes: alarm
    )
}

/// 0x40 日程命令分发器。主线程隔离，内部维护 requestId 幂等缓存。
@MainActor
final class CalendarBleCommandHandler: ObservableObject {
    static let shared = CalendarBleCommandHandler()

    @Published private(set) var lastDetail: String = ""

    /// 已成功写入的 requestId -> 回执 detail。重发只补回执，不重复建条目。
    private var handled: [UInt32: String] = [:]
    private var handledOrder: [UInt32] = []
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "CalendarBLE"
    )

    private init() {}

    /// 挂在 XingheBLE.onCalendarCommand 上；收到一帧 0x40 后调用。
    func handle(_ data: Data) async {
        guard let cmd = parseCalendarCommand(data) else {
            logger.notice("calendar frame parse failed bytes=\(data.count)")
            return
        }
        logger.notice("calendar frame request=\(cmd.requestId) target=\(cmd.target) title=\(cmd.title, privacy: .public)")

        // 幂等：同一 requestId 已成功写入过 -> 只补 ACK + result。
        if let cached = handled[cmd.requestId] {
            logger.notice("calendar duplicate request=\(cmd.requestId), resend receipt only")
            XingheBLE.shared.notifyCalendarAck(requestId: cmd.requestId)
            XingheBLE.shared.notifyCalendarResult(
                requestId: cmd.requestId, ok: true, detail: cached
            )
            return
        }

        // 先回 ACK：华为端 4 秒等确认不依赖 EventKit 耗时。
        XingheBLE.shared.notifyCalendarAck(requestId: cmd.requestId)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let startDate = Date(timeIntervalSince1970: TimeInterval(cmd.startEpoch))
        let endDate = startDate.addingTimeInterval(TimeInterval(cmd.durationMinutes) * 60)

        let payload = CalendarEventPayload(
            title: cmd.title,
            start: iso.string(from: startDate),
            end: iso.string(from: endDate),
            notes: nil,
            location: nil,
            calendarName: nil,
            uid: String(cmd.requestId),
            reminderMinutes: cmd.alarmMinutes.map { Int($0) },
            recurrence: nil
        )

        let result = await CalendarKitWriter.shared.write(payload)
        let ok = result.ok
        // detail 截到 100 字符：0x20 帧上限 180 字节，JSON 外层约占 70 字节。
        let detail = String(result.message.prefix(100))
        lastDetail = detail
        if ok {
            remember(requestId: cmd.requestId, detail: detail)
        }
        XingheBLE.shared.notifyCalendarResult(
            requestId: cmd.requestId, ok: ok, detail: detail
        )
        logger.notice("calendar write done request=\(cmd.requestId) ok=\(ok)")
    }

    private func remember(requestId: UInt32, detail: String) {
        if handled[requestId] == nil {
            handledOrder.append(requestId)
        }
        handled[requestId] = detail
        // 只保留最近 64 条，避免长驻进程无界增长。
        while handledOrder.count > 64, let oldest = handledOrder.first {
            handledOrder.removeFirst()
            handled.removeValue(forKey: oldest)
        }
    }
}
