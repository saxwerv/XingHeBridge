import EventKit
import Foundation
import os

/// 一条来自华为端、准备写入 iPhone 本机日历的日程。
struct CalendarEventPayload: Codable {
    var title: String
    /// ISO8601 时间戳，例如 "2026-12-15T10:00:00Z"
    var start: String
    var end: String
    var notes: String?
    var location: String?
    /// 目标日历名；为空时写到默认日历。
    var calendarName: String?
    /// 可选：防重复写入的标识；为空时由服务端生成。
    var uid: String?
    /// 提前多少分钟提醒；nil 或 0 表示不提醒。对应 event.alarms。
    var reminderMinutes: Int?
    /// 重复规则英文枚举：daily/weekly/biweekly/monthly/yearly；nil 表示不重复。
    var recurrence: String?
}

struct CalendarWriteResult {
    let ok: Bool
    let message: String
    /// 写入成功时返回系统分配的事件标识。
    let eventIdentifier: String?
}

/// EventKit 写入器。只负责“申请权限 + 把 payload 写进系统日历”，不涉及 HTTP。
@MainActor
final class CalendarKitWriter: ObservableObject {
    static let shared = CalendarKitWriter()

    enum AuthState: Equatable {
        case notDetermined
        case denied
        case limited
        case authorized
        case unavailable
    }

    @Published private(set) var authState: AuthState = .notDetermined
    @Published private(set) var lastResult: String = ""
    @Published private(set) var writeCount: Int = 0

    private let store = EKEventStore()
    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "Calendar"
    )

    private init() {}

    // MARK: - 权限

    nonisolated func currentAuthState() -> AuthState {
        CalendarKitWriter.resolveAuthState()
    }

    nonisolated private static func resolveAuthState() -> AuthState {
        if #available(iOS 17.0, *) {
            switch EKEventStore.authorizationStatus(for: .event) {
            case .notDetermined: return .notDetermined
            case .denied, .restricted: return .denied
            case .writeOnly: return .limited
            case .fullAccess: return .authorized
            @unknown default: return .unavailable
            }
        } else {
            switch EKEventStore.authorizationStatus(for: .event) {
            case .notDetermined: return .notDetermined
            case .denied, .restricted: return .denied
            case .authorized: return .authorized
            @unknown default: return .unavailable
            }
        }
    }

    /// 请求日历访问权限。
    /// 因为需要「读取」本机日历（近场拉取），这里申请完全访问：
    /// iOS 17+ 用 requestFullAccessToEvents；iOS 16 用旧的 requestAccess(to: .event)。
    @discardableResult
    func requestAccess() async -> AuthState {
        let granted: Bool
        if #available(iOS 17.0, *) {
            do {
                granted = try await store.requestFullAccessToEvents()
            } catch {
                logger.error("requestFullAccessToEvents failed: \(String(describing: error), privacy: .public)")
                granted = false
            }
        } else {
            granted = await withCheckedContinuation { continuation in
                store.requestAccess(to: .event) { ok, _ in
                    continuation.resume(returning: ok)
                }
            }
        }
        let state = CalendarKitWriter.resolveAuthState()
        authState = state
        return state
    }

    // MARK: - 写入

    /// 把一条日程写入系统日历。调用前应确保已授权。
    func write(_ payload: CalendarEventPayload) async -> CalendarWriteResult {
        let state = CalendarKitWriter.resolveAuthState()
        authState = state
        guard state == .authorized || state == .limited else {
            let message = state == .denied
                ? "日历权限被拒绝，请到 设置 → 星河桥 → 日历 里允许。"
                : "尚未获得日历权限，请先在日程页点“允许日历权限”。"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }

        let startDate = CalendarKitWriter.parseISO8601(payload.start)
        let endDate = CalendarKitWriter.parseISO8601(payload.end)
        guard let start = startDate else {
            let message = "schedule 时间格式无效：\(payload.start)"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
        let end = endDate ?? start.addingTimeInterval(3600)

        guard let calendar = pickCalendar(name: payload.calendarName) else {
            let message = "没有可用的可写日历。"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }

        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = payload.title.isEmpty ? "（未命名日程）" : payload.title
        event.startDate = start
        event.endDate = max(end, start)
        if let notes = payload.notes, !notes.isEmpty {
            event.notes = notes
        }
        if let location = payload.location, !location.isEmpty {
            event.location = location
        }
        // 提前提醒：EKAlarm(relativeOffset:) 用负秒数表示“开始前 N 秒”
        if let minutes = payload.reminderMinutes, minutes > 0 {
            event.alarms = [EKAlarm(relativeOffset: -Double(minutes * 60))]
        }
        // 重复规则
        if let rule = CalendarKitWriter.recurrenceRule(for: payload.recurrence) {
            event.recurrenceRules = [rule]
        }

        do {
            try store.save(event, span: .thisEvent, commit: true)
            writeCount += 1
            let identifier = event.eventIdentifier
            lastResult = "已写入「\(calendar.title)」：\(event.title ?? "")"
            logger.notice("saved event to calendar \(calendar.title, privacy: .public)")
            return CalendarWriteResult(ok: true, message: lastResult, eventIdentifier: identifier)
        } catch {
            let message = "写入日历失败：\(error.localizedDescription)"
            lastResult = message
            logger.error("save event failed: \(String(describing: error), privacy: .public)")
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
    }

    // MARK: - 修改 / 删除

    /// 按 uid 修改一条已存在的日程。uid 是读取时回传的 eventIdentifier。
    /// 注意：eventIdentifier 由系统分配，同一条日程在被重建前保持稳定；
    /// 若已被删除或跨设备同步导致失效，event(withIdentifier:) 返回 nil。
    func update(uid: String, _ payload: CalendarEventPayload) async -> CalendarWriteResult {
        let state = CalendarKitWriter.resolveAuthState()
        authState = state
        guard state == .authorized || state == .limited else {
            let message = "尚未获得日历权限，请先在日程页点“允许日历权限”。"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
        guard let event = store.event(withIdentifier: uid) else {
            let message = "找不到要修改的日程（uid 可能已失效，请重新拉取）"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
        // 时间：给了才改；end 缺失时按 start + 1h
        if let start = CalendarKitWriter.parseISO8601(payload.start) {
            event.startDate = start
            if let end = CalendarKitWriter.parseISO8601(payload.end) {
                event.endDate = max(end, start)
            } else {
                event.endDate = start.addingTimeInterval(3600)
            }
        }
        if !payload.title.isEmpty { event.title = payload.title }
        // 备注 / 地点：传了就覆盖（空串表示清空）
        if let notes = payload.notes { event.notes = notes.isEmpty ? nil : notes }
        if let location = payload.location { event.location = location.isEmpty ? nil : location }
        // 提醒：>0 设置；0 表示清空
        if let minutes = payload.reminderMinutes, minutes > 0 {
            event.alarms = [EKAlarm(relativeOffset: -Double(minutes * 60))]
        } else {
            event.alarms = nil
        }
        // 重复：有规则设置；无规则清空
        if let rule = CalendarKitWriter.recurrenceRule(for: payload.recurrence) {
            event.recurrenceRules = [rule]
        } else {
            event.recurrenceRules = nil
        }
        do {
            try store.save(event, span: .thisEvent, commit: true)
            lastResult = "已修改日程：\(event.title ?? "")"
            logger.notice("updated event \(uid, privacy: .public)")
            return CalendarWriteResult(ok: true, message: lastResult, eventIdentifier: event.eventIdentifier)
        } catch {
            let message = "修改日程失败：\(error.localizedDescription)"
            lastResult = message
            logger.error("update event failed: \(String(describing: error), privacy: .public)")
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
    }

    /// 按 uid 删除一条日程。
    func delete(uid: String) async -> CalendarWriteResult {
        let state = CalendarKitWriter.resolveAuthState()
        authState = state
        guard state == .authorized || state == .limited else {
            let message = "尚未获得日历权限，请先在日程页点“允许日历权限”。"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
        guard let event = store.event(withIdentifier: uid) else {
            let message = "找不到要删除的日程（uid 可能已失效，请重新拉取）"
            lastResult = message
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
        let title = event.title ?? ""
        do {
            try store.remove(event, span: .thisEvent, commit: true)
            lastResult = "已删除日程：\(title)"
            logger.notice("deleted event \(uid, privacy: .public)")
            return CalendarWriteResult(ok: true, message: lastResult, eventIdentifier: nil)
        } catch {
            let message = "删除日程失败：\(error.localizedDescription)"
            lastResult = message
            logger.error("delete event failed: \(String(describing: error), privacy: .public)")
            return CalendarWriteResult(ok: false, message: message, eventIdentifier: nil)
        }
    }

    /// 把华为端传来的重复枚举转成 EKRecurrenceRule。biweekly 用 weekly + interval 2。
    nonisolated private static func recurrenceRule(for raw: String?) -> EKRecurrenceRule? {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
        // 便利初始化器：按频率 + interval 重复，end: nil 表示无限重复；
        // 具体星期几沿用起始日期那天。
        switch raw {
        case "daily":
            return EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        case "weekly":
            return EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
        case "biweekly":
            return EKRecurrenceRule(recurrenceWith: .weekly, interval: 2, end: nil)
        case "monthly":
            return EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
        case "yearly":
            return EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
        default:
            return nil
        }
    }

    private func pickCalendar(name: String?) -> EKCalendar? {
        // 优先按名字匹配可写日历
        if let name = name, !name.isEmpty,
           let matched = store.calendars(for: .event).first(where: {
               $0.title == name && $0.allowsContentModifications
           }) {
            return matched
        }
        // 否则取默认日历
        if let defaultCalendar = store.defaultCalendarForNewEvents {
            return defaultCalendar
        }
        return store.calendars(for: .event).first(where: { $0.allowsContentModifications })
    }

    // MARK: - 读取

    /// 读取本机日历在 [from, to] 区间内的日程。
    /// 需要完全访问权限（iOS 17+: requestFullAccessToEvents）。
    func readEvents(from: Date, to: Date) async -> CalendarReadResult {
        let state = CalendarKitWriter.resolveAuthState()
        authState = state
        guard state == .authorized else {
            let message = state == .limited
                ? "当前是仅写权限，读取需要完全访问权限。请到 设置 → 星河桥 → 日历 里改为完全访问。"
                : "尚未获得日历读取权限，请先在日程页点“允许日历权限”。"
            return CalendarReadResult(ok: false, message: message, events: [])
        }

        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        let raw = store.events(matching: predicate)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var items: [CalendarReadItem] = []
        for ev in raw {
            let startDate = ev.startDate ?? from
            let endDate = ev.endDate ?? startDate
            // 提前提醒：取第一个相对偏移 alarm，负秒数换算成“提前多少分钟”
            var reminderMinutes = 0
            if let offset = ev.alarms?.first?.relativeOffset, offset < 0 {
                reminderMinutes = Int(-offset / 60.0)
            }
            // 重复规则：按 frequency + interval 反推枚举
            let recurrence = CalendarKitWriter.recurrenceCode(
                frequency: ev.recurrenceRules?.first?.frequency,
                interval: ev.recurrenceRules?.first?.interval ?? 1
            )
            items.append(CalendarReadItem(
                uid: ev.eventIdentifier ?? "",
                title: ev.title ?? "(无标题)",
                start: iso.string(from: startDate),
                end: iso.string(from: endDate),
                location: ev.location ?? "",
                notes: ev.notes ?? "",
                calendar: ev.calendar?.title ?? "",
                reminderMinutes: reminderMinutes,
                recurrence: recurrence
            ))
        }
        items.sort { $0.start < $1.start }

        // 转换成本地时间显示用（保留 ISO 给网络传输）
        return CalendarReadResult(ok: true, message: "读取到 \(items.count) 条日程", events: items)
    }

    /// EKRecurrenceFrequency + interval 反推成华为端约定的英文枚举。
    nonisolated private static func recurrenceCode(frequency: EKRecurrenceFrequency?,
                                                   interval: Int) -> String {
        guard let frequency = frequency else { return "" }
        switch frequency {
        case .daily:
            return "daily"
        case .weekly:
            return interval == 2 ? "biweekly" : "weekly"
        case .monthly:
            return "monthly"
        case .yearly:
            return "yearly"
        @unknown default:
            return ""
        }
    }

    // MARK: - 时间解析

    /// 兼容 ISO8601 带/不带毫秒、带时区偏移的几种写法。
    nonisolated static func parseISO8601(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }

        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }

        // 无时区后缀：按本机时区理解
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        local.timeZone = TimeZone.current
        if let date = local.date(from: trimmed) { return date }
        return nil
    }
}


/// 一条从本机日历读出的日程（网络传输用）。
struct CalendarReadItem: Codable {
    let uid: String
    let title: String
    let start: String
    let end: String
    let location: String
    let notes: String
    let calendar: String
    let reminderMinutes: Int
    let recurrence: String
}

struct CalendarReadResult {
    let ok: Bool
    let message: String
    let events: [CalendarReadItem]
}
