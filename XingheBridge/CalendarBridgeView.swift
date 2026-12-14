import SwiftUI

/// 功能中心里「日程同步」的内容区，嵌在 FeatureDetailView 的 activeContent 里。
struct CalendarBridgeView: View {
    @ObservedObject private var server = CalendarBridgeServer.shared
    @ObservedObject private var writer = CalendarKitWriter.shared

    var body: some View {
        Group {
            authSection
            statusSection
            receivedSection
        }
    }

    // MARK: - 权限

    @ViewBuilder
    private var authSection: some View {
        HStack(spacing: 10) {
            Image(systemName: authIcon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(authColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("日历写入权限")
                    .font(.system(size: 13, weight: .medium))
                Text(authText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if authState == .notDetermined {
                Button("允许") {
                    Task { await writer.requestAccess() }
                }
                .font(.system(size: 12, weight: .medium))
            }
        }
    }

    private var authState: CalendarKitWriter.AuthState {
        writer.currentAuthState()
    }

    private var authIcon: String {
        switch authState {
        case .authorized, .limited: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        default: return "calendar.badge.exclamationmark"
        }
    }

    private var authColor: Color {
        switch authState {
        case .authorized, .limited: return .green
        case .denied: return .red
        default: return .orange
        }
    }

    private var authText: String {
        switch authState {
        case .authorized: return "已允许（完全访问）"
        case .limited: return "已允许（仅写入）"
        case .denied: return "已拒绝，请到 设置 → 星河桥 → 日历 里开启"
        case .notDetermined: return "尚未授权，点右侧“允许”"
        case .unavailable: return "设备不支持日历"
        }
    }

    // MARK: - 服务状态

    @ViewBuilder
    private var statusSection: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(server.running ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.running ? "服务运行中" : "服务未运行")
                    .font(.system(size: 13, weight: .medium))
                Text(server.status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }

        if server.running {
            VStack(alignment: .leading, spacing: 2) {
                Text("华为端填写下面地址即可发送日程")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("http://\(server.localIP):\(CalendarBridgeServer.port)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: - 收到的日程

    @ViewBuilder
    private var receivedSection: some View {
        let events: [CalendarReceivedEvent] = server.recentEvents
        if events.isEmpty {
            Text("还没有收到日程。在华为端发送后，这里会显示写入结果。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else {
            ForEach(events) { event in
                CalendarEventRow(event: event)
            }
        }
    }
}

/// 单条收到日程的展示行。
private struct CalendarEventRow: View {
    let event: CalendarReceivedEvent

    private var tint: Color {
        event.ok ? Color.green : Color.red
    }

    private var iconName: String {
        event.ok ? "calendar.badge.checkmark" : "calendar.badge.exclamationmark"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(event.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("\(event.start) → \(event.end)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text(event.message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(event.ok ? Color.secondary : Color.red)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 2)
    }
}
