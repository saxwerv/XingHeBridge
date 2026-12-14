import Combine
import SwiftUI
import UIKit

struct FeatureRow: View {
    let feature: FeatureModule
    @ObservedObject private var modules = ModuleManager.shared

    private var isActive: Bool {
        modules.activeFeature == feature
    }

    private var isRunning: Bool {
        modules.isPreciselyRunning(feature)
    }

    private var statusText: String {
        if isRunning { return "运行中" }
        if isActive, modules.state.isBusy { return modules.state.title }
        if isActive { return "异常" }
        return "未开启"
    }

    private var statusColor: Color {
        if isRunning { return .green }
        if !isActive { return .secondary }
        switch modules.state {
        case .starting, .stopping: return .blue
        case .error: return .red
        case .off, .running: return .orange
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: feature.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? XHPalette.primaryBlue : XHPalette.secondaryText)
                .frame(width: 34, height: 34)
                .background(
                    (isActive ? XHPalette.primaryBlue : XHPalette.secondaryText)
                        .opacity(0.10)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(feature.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                Text(feature.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(statusText)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(statusColor.opacity(0.10))
                .clipShape(Capsule())
        }
        .padding(.vertical, 3)
    }
}

struct FeatureDetailView: View {
    let feature: FeatureModule

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var notifications: NotificationCoordinator
    @ObservedObject private var bluetooth = XingheBLE.shared
    @ObservedObject private var modules = ModuleManager.shared
    @ObservedObject private var clipboard = ClipboardSync.shared
    @ObservedObject private var fileServer = FileBridgeServer.shared
    @ObservedObject private var gallery = GalleryServer.shared

    @State private var showConnect = false
    @State private var showFileManager = false
    @State private var message = ""

    private var isActive: Bool {
        modules.isPreciselyRunning(feature)
    }

    private var isSelectedButMismatched: Bool {
        modules.activeFeature == feature && !isActive
    }

    private var bleConnected: Bool {
        bluetooth.connectedCount > 0
    }

    var body: some View {
        List {
            Section {
                connectionBanner
            }

            Section("使用前必读") {
                guideContent
            }

            Section("连接与资源") {
                resourceRows
            }

            Section("功能开关") {
                primaryButton
                if !modules.lastError.isEmpty {
                    Text(modules.lastError)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
                if isSelectedButMismatched {
                    Text(listeningMismatchText)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                    Button("强制切回\(feature.title)") {
                        Task {
                            await modules.activate(feature, force: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            if feature == .continuity {
                Section {
                    receivedHuaweiContent
                } header: {
                    HStack {
                        Label("华为发来的内容", systemImage: "tray.full.fill")
                        Spacer()
                        Text("\(notifications.receivedEvents.count) 条")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if isActive {
                Section("使用中") {
                    activeContent
                }
            }

            Section("常见问题") {
                faqContent
            }
        }
        .listStyle(.insetGrouped)
        .onAppear(perform: notifications.reloadReceivedEvents)
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.willEnterForegroundNotification
            )
        ) { _ in
            notifications.reloadReceivedEvents()
        }
        .navigationTitle(feature.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showConnect) {
            NavigationStack {
                ConnectHuaweiView()
                    .environmentObject(settings)
                    .environmentObject(notifications)
            }
        }
        .sheet(isPresented: $showFileManager) {
            FileFolderManagerView()
        }
    }

    // MARK: - 连接横幅

    private var connectionBanner: some View {
        Button {
            showConnect = true
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(bannerDotColor)
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 3) {
                    Text(bannerTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(currentFeatureLine)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private var bannerDotColor: Color {
        if feature == .calendar {
            return modules.isPreciselyRunning(.calendar) ? Color.green : Color.orange
        }
        return bleConnected ? Color.green : Color.orange
    }

    private var bannerTitle: String {
        if feature == .calendar {
            return modules.isPreciselyRunning(.calendar) ? "日程服务 · 运行中" : "日程服务 · 等待开启"
        }
        return bleConnected ? "蓝牙保活 · 已连接" : "蓝牙保活 · 等待连接"
    }

    private var currentFeatureLine: String {
        if let active = modules.activeFeature {
            let detail = modules.isPreciselyRunning(active)
                ? "运行中"
                : "未就绪"
            return "当前：\(active.title) · \(detail)"
        }
        return "当前：仅蓝牙保活"
    }

    // MARK: - 使用说明

    @ViewBuilder
    private var guideContent: some View {
        switch feature {
        case .clipboard:
            guideStep(1, "iPhone 打开星河桥", "允许蓝牙和通知。蓝牙保活显示“已连接”后，iPhone 的剪贴板变化会在心跳窗口内被读取。")
            guideStep(2, "华为打开 BLELive", "BLELive 监听 18082；iPhone 读取剪贴板后直接 POST 到华为，失败才走 BLE/relay 兜底。")
            guideStep(3, "复制后取用", "在 iPhone 复制文本，然后让华为亮屏或点“请求 iPhone 同步剪贴板”。iOS 后台静默读取仍受系统限制。")
        case .continuity:
            guideStep(1, "先连蓝牙", "两端蓝牙保活显示已连接。接续 18081 由华为监听，iPhone 只保存 BLE 发来的华为地址，不监听本机 18081。")
            guideStep(2, "iPhone 开启接续", "在控制中心开启“跨设备接续”，确认已收到华为直推地址和 Token。")
            guideStep(3, "从分享面板发送", "Safari 或其他 App 分享网页、文本或文件，选择“发送到华为”。华为 BLELive 的接续页会出现卡片。")
        case .files:
            guideStep(1, "iPhone 开启文管", "开启“分布式文管”后，18083 只会开放 `/v1/fs` 路由；共享目录授权一次即可长期使用。")
            guideStep(2, "华为扫码或手填", "BLELive → 分布式文管 → 点“扫码连接文管”，扫 iPhone 的文管二维码（18083）；也可手动填 IP、18083、Token。")
            guideStep(3, "浏览与传输", "华为可以列目录、预览、下载、上传、改名和删除；iPhone 需要保持星河桥前台。")
        case .gallery:
            guideStep(1, "iPhone 开启图库", "开启“分布式图库”，允许照片访问；18080 只会在该功能开启时监听。")
            guideStep(2, "华为进入图库页", "BLELive → 分布式图库 → 点“扫码连接图库”，扫 iPhone 的图库二维码（18080）；也可手动填 IP、18080、Token。")
            guideStep(3, "浏览与保存", "在华为看相册、时刻、搜索和预览；可以把照片保存到华为，也可以从华为相册上传到 iPhone。")
        case .calendar:
            guideStep(1, "iPhone 开启日程", "开启“日程同步”，允许日历写入权限；18084 只会在该功能开启时监听。")
            guideStep(2, "华为连局域网地址", "两台手机连同一 WiFi，华为端填 http://<iPhone-IP>:18084 或扫日程二维码。")
            guideStep(3, "发送日程写入", "华为端 POST /v1/calendar/event，iPhone 用 EventKit 写进本机日历。")
        case .agent:
            guideStep(1, "配置 relay", "在“设备与连接”里填写 relay 地址、Token、Device ID 和华为 Device ID。")
            guideStep(2, "开启 Siri 指令", "控制中心开启后，星河桥才会允许 App Intent 向华为发命令。")
            guideStep(3, "对 Siri 说话", "例如“用星河桥找我的华为”“用星河桥让华为导航回家”。华为 BLELive 需要在前台。")
        }
    }

    private func guideStep(_ index: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(XHPalette.primaryBlue))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 资源状态

    @ViewBuilder
    private var resourceRows: some View {
        resourceRow(
            "蓝牙保活",
            value: bleConnected ? "已连接" : "等待连接",
            ok: bleConnected
        )

        if let port = feature.servicePort {
            resourceRow(
                (feature == .continuity || feature == .clipboard)
                    ? "华为接收端"
                    : "本机监听",
                value: portStatusText(port),
                ok: portIsReady(port)
            )
        }

        if feature != .agent, feature != .gallery {
            resourceRow(
                "局域网地址",
                value: FileBridgeServer.shared.currentIPAddress(),
                ok: FileBridgeServer.shared.currentIPAddress() != "-"
            )
        }

        resourceRow(
            "Relay",
            value: settings.isConfigured ? "已配置" : "未配置",
            ok: settings.isConfigured
        )

        if feature == .continuity {
            resourceRow(
                "共享存储",
                value: settings.sharedGroupAvailable ? "App Group 已启用" : "不可用",
                ok: settings.sharedGroupAvailable
            )
        }
    }

    private func portIsReady(_ port: String) -> Bool {
        if port == "18080" {
            return gallery.running && gallery.port == 18080
        }
        if port == "18081" || port == "18082" {
            if port == "18081" {
                return continuityReceiverConfigured
                    && modules.continuityProbeAt != nil
            }
            return continuityReceiverConfigured
        }
        guard let scope = bridgeScope(for: feature) else { return false }
        return fileServer.isListening(scope: scope)
    }

    private func portStatusText(_ port: String) -> String {
        if port == "18080" {
            return gallery.running ? "已监听 18080" : "未监听 18080"
        }
        if port == "18081" {
            if modules.isPreciselyRunning(.continuity) {
                return "18081 · 华为已就绪"
            }
            return continuityReceiverConfigured
                ? "18081 · 华为监听（未探测）"
                : "18081 · 等待华为端点"
        }
        if port == "18082" {
            return continuityReceiverConfigured
                ? "18082 · 华为监听"
                : "18082 · 等待华为端点"
        }
        guard let scope = bridgeScope(for: feature) else {
            return "未监听 \(port)"
        }
        if fileServer.isListening(scope: scope) {
            return "实际监听 \(fileServer.listeningPort ?? 0)"
        }
        if let actual = fileServer.listeningPort {
            let occupiedBy = fileServer.listeningScopes
                .map(scopeTitle)
                .sorted()
                .joined(separator: "、")
            return "未监听 \(port)（当前 \(actual) \(occupiedBy)占用）"
        }
        return "未监听 \(port)"
    }

    private func bridgeScope(for feature: FeatureModule) -> FileBridgeScope? {
        switch feature {
        case .files: return .files
        case .continuity: return .continuity
        case .clipboard, .gallery, .calendar, .agent: return nil
        }
    }

    private func scopeTitle(_ scope: FileBridgeScope) -> String {
        switch scope {
        case .clipboard: return "剪贴板"
        case .continuity: return "接续兼容"
        case .files: return "文管"
        }
    }

    private var continuityReceiverConfigured: Bool {
        guard bleConnected else { return false }
        return ContinuityConfig.load().isDirectConfigured
    }

    private var listeningMismatchText: String {
        if feature == .continuity || feature == .clipboard {
            let port = feature.servicePort ?? "无"
            if !continuityReceiverConfigured {
                return "\(feature.title)已选择，但华为 \(port) 端点未配置。iPhone 不监听该接收端口属于正常。"
            }
            let reason = modules.lastError.isEmpty
                ? "尚未完成启动校验"
                : modules.lastError
            return "\(feature.title)未就绪：\(reason)"
        }
        let expected = feature.servicePort ?? "无"
        let actual = fileServer.listeningPort.map { String($0) } ?? "无"
        let scopes = fileServer.listeningScopes
            .map(scopeTitle)
            .sorted()
            .joined(separator: "、")
        return "\(feature.title)已选择，但实际监听 \(actual)（\(scopes.isEmpty ? "无" : scopes)），要求 \(expected)。"
    }

    private func resourceRow(_ title: String, value: String, ok: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 13))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ok ? Color.secondary : Color.orange)
        }
    }

    // MARK: - 开启/停止

    private var primaryButton: some View {
        Button {
            if !bleConnected && feature != .calendar {
                showConnect = true
                return
            }
            Task {
                if isActive {
                    await modules.deactivate()
                } else {
                    await modules.activate(
                        feature,
                        force: isSelectedButMismatched
                    )
                }
            }
        } label: {
            HStack(spacing: 8) {
                if modules.isSwitching || modules.state.isBusy {
                    ProgressView()
                        .tint(.white)
                }
                Text(primaryButtonTitle)
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .foregroundStyle(.white)
            .background(
                isActive ? Color.red.opacity(0.88) : XHPalette.primaryBlue
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(modules.isSwitching || modules.state.isBusy)
    }

    private var primaryButtonTitle: String {
        if modules.isSwitching || modules.state.isBusy {
            return modules.state.title
        }
        if !bleConnected && feature != .calendar {
            return "去连接华为"
        }
        if isActive {
            return "停止\(feature.title)"
        }
        if isSelectedButMismatched {
            return "强制切回\(feature.title)"
        }
        return "开启\(feature.title)"
    }

    // MARK: - 使用中

    @ViewBuilder
    private var activeContent: some View {
        switch feature {
        case .clipboard:
            clipboardContent
        case .continuity:
            continuityContent
        case .files:
            filesContent
        case .gallery:
            galleryContent
        case .calendar:
            CalendarBridgeView()
        case .agent:
            agentContent
        }
    }

    @ViewBuilder
    private var clipboardContent: some View {
        clipboardControls
        clipboardReadout
    }

    @ViewBuilder
    private var clipboardControls: some View {
        Toggle("后台监听 iPhone 剪贴板", isOn: $clipboard.enabled)
        Toggle("优先使用局域网直连", isOn: $clipboard.directEnabled)

        if !clipboard.directEnabled {
            TextField("huawei-demo", text: $settings.clipboardTargetDeviceId)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Button("立即读取当前剪贴板") {
            clipboard.testRead()
        }

        Button("立即发送当前剪贴板到华为") {
            clipboard.sendCurrentClipboardNow()
        }

        Button("发送剪贴板同步测试通知") {
            Task {
                await notifications.scheduleClipboardSyncRequest(
                    nonce: UInt32.random(in: 1...UInt32.max),
                    receivedAt: Date(),
                    appState: Stage0Diagnostics.applicationState()
                )
            }
        }
    }

    @ViewBuilder
    private var clipboardReadout: some View {
        LabeledContent("状态", value: clipboard.status)
        LabeledContent("后台读取次数", value: "\(clipboard.backgroundReads)")
        LabeledContent("最近字符数", value: "\(clipboard.lastReadCharacters)")

        if let lastReadAt = clipboard.lastReadAt {
            LabeledContent(
                "最近读取",
                value: lastReadAt.formatted(date: .omitted, time: .standard)
            )
        }

        Text(clipboard.lastProbe)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

        if !clipboard.lastError.isEmpty {
            Text(clipboard.lastError)
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }

        Text("iOS 可能在首次读取时弹出“允许粘贴”。系统拒绝时，后台监听无法绕过。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var continuityContent: some View {
        LabeledContent("待补发", value: "\(ContinuityStore.shared.pendingCount) 条")
        LabeledContent(
            "华为探测",
            value: modules.continuityProbeAt?.formatted(
                date: .omitted,
                time: .standard
            ) ?? "未探测"
        )

        TextField("huawei-demo", text: $settings.continuityTargetDeviceId)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

        Button("立即补发待发送接续") {
            Task { @MainActor in
                let report = await ContinuityDelivery.shared.drain(
                    config: ContinuityConfig.load()
                )
                var parts: [String] = []
                if report.sent > 0 { parts.append("已发送 \(report.sent) 条") }
                if report.expired > 0 { parts.append("已过期 \(report.expired) 条") }
                if report.remaining > 0 { parts.append("剩余 \(report.remaining) 条") }
                if let error = report.error { parts.append("失败：\(error)") }
                message = parts.isEmpty ? "没有待发送记录" : parts.joined(separator: "；")
            }
        }

        Text("分享扩展会把 URL/文件直推华为 18081、文本直推 18082；失败只排队，不自动开启功能。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var receivedHuaweiContent: some View {
        if notifications.receivedEvents.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "tray")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(XHPalette.secondaryText)
                    .frame(width: 34, height: 34)
                    .background(Color.secondary.opacity(0.10))
                    .clipShape(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text("还没有收到华为内容")
                        .font(.system(size: 13, weight: .medium))
                    Text("在华为分享链接、文本或文件后会出现在这里；BLE 已连接时不需要把 BLELive 留在前台。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
        } else {
            ForEach(
                Array(notifications.receivedEvents.prefix(10)),
                id: \.eventId
            ) { event in
                Button {
                    openReceivedEvent(event)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: receivedKind(for: event).icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(receivedKind(for: event).tint)
                            .frame(width: 34, height: 34)
                            .background(receivedKind(for: event).tint.opacity(0.10))
                            .clipShape(
                                RoundedRectangle(
                                    cornerRadius: 10,
                                    style: .continuous
                                )
                            )

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(receivedTitle(for: event))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(XHPalette.text)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Text(receivedKind(for: event).label)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(receivedKind(for: event).tint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        receivedKind(for: event).tint.opacity(0.10)
                                    )
                                    .clipShape(Capsule())
                            }
                            Text(receivedSubtitle(for: event))
                                .font(.system(size: 11))
                                .foregroundStyle(XHPalette.secondaryText)
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                Text(receivedTime(for: event))
                                    .font(.system(size: 10))
                                    .foregroundStyle(XHPalette.secondaryText)
                                Spacer(minLength: 4)
                                Text(event.targetURL.isEmpty ? "查看" : "打开")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(XHPalette.primaryBlue)
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(XHPalette.primaryBlue)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.07))
                    .clipShape(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
            HStack {
                Button("刷新") {
                    notifications.reloadReceivedEvents()
                }
                .font(.system(size: 12))
                Spacer()
                Button("清空记录", role: .destructive) {
                    notifications.clearReceivedEvents()
                }
                .font(.system(size: 12))
            }
        }
    }

    @MainActor
    private func openReceivedEvent(_ event: BridgeEvent) {
        let target = event.targetURL.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if target.isEmpty || target == "xinghebridge://open" {
            message = event.body.isEmpty
                ? "这条内容没有可打开的链接"
                : event.body
            return
        }
        notifications.handleNotificationTap(targetURL: target)
    }

    private func receivedKind(
        for event: BridgeEvent
    ) -> (label: String, icon: String, tint: Color) {
        let target = event.targetURL.lowercased()
        if target.isEmpty || target.hasPrefix("xinghebridge://") {
            return ("文本", "text.alignleft", .orange)
        }
        if target.contains("bilibili.com") || target.contains("b23.tv") {
            return (
                "B站",
                "play.rectangle.fill",
                Color(red: 0.93, green: 0.30, blue: 0.52)
            )
        }
        if target.contains("douyin.com") || target.contains("iesdouyin.com") {
            return ("抖音", "play.rectangle.fill", .black)
        }
        if target.contains("xiaohongshu.com") || target.contains("xhslink.com") {
            return (
                "小红书",
                "book.fill",
                Color(red: 0.92, green: 0.16, blue: 0.24)
            )
        }
        if target.contains("/v1/fs/") || target.hasPrefix("file://") {
            return ("文件", "doc.fill", .blue)
        }
        return ("网页", "safari.fill", XHPalette.primaryBlue)
    }

    private func receivedTitle(for event: BridgeEvent) -> String {
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = event.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty ||
            title.contains("华为分享") ||
            title.contains("华为内容") {
            if !body.isEmpty { return body }
        }
        if !title.isEmpty { return title }
        return body.isEmpty ? "来自华为的内容" : body
    }

    private func receivedSubtitle(for event: BridgeEvent) -> String {
        let body = event.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty, body != receivedTitle(for: event) {
            return body
        }
        if let host = URL(string: event.targetURL)?.host, !host.isEmpty {
            return host
        }
        return event.targetURL
    }

    private func receivedTime(for event: BridgeEvent) -> String {
        guard let created = event.createdAt else { return "刚刚" }
        let date = Date(timeIntervalSince1970: created)
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder
    private var filesContent: some View {
        LabeledContent("服务状态", value: fileServer.status)
        LabeledContent("共享目录", value: "\(fileServer.rootCount) 个")
        LabeledContent("局域网地址", value: fileServer.localIP)

        Button("管理共享文件夹") {
            showFileManager = true
        }

        Button("复制连接地址") {
            UIPasteboard.general.string =
                "http://\(fileServer.localIP):\(fileServer.port)/v1/fs/ping?t=\(fileServer.token)"
            message = "已复制 \(fileServer.port) 文件服务地址"
        }

        Text("iOS 只允许访问用户亲自选择的目录；iPhone 需要保持星河桥前台。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var galleryContent: some View {
        LabeledContent("服务状态", value: gallery.status)
        LabeledContent("相册", value: "\(gallery.albumCount) 个")
        LabeledContent("照片/视频", value: "\(gallery.photoCount) 项")
        LabeledContent("照片权限", value: gallery.authStatus)

        Button("刷新统计") {
            Task { await gallery.refreshCounts() }
        }

        if gallery.authStatus == "仅部分照片" {
            Text("仅部分照片：请到 设置 → 星河桥 → 照片 选择“完全访问”。")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        }

        Text("18080 只在图库功能开启时监听；华为需要与 iPhone 在同一 Wi-Fi 或热点。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var agentContent: some View {
        LabeledContent("Relay", value: settings.isConfigured ? "已配置" : "未配置")
        LabeledContent("目标华为", value: settings.continuityTargetDeviceId)
        LabeledContent("本机 Device ID", value: settings.deviceId)

        Button("检查配置") {
            message = settings.isConfigured
                ? "relay 配置完整，可以尝试对 Siri 说“用星河桥找我的华为”。"
                : "请先在设备与连接里填写 relay 地址和 Token。"
        }

        Text("Siri 示例：用星河桥找我的华为；用星河桥让华为导航回家；用星河桥把文字发到华为。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)

        Text("华为 BLELive 需要在前后台轮询窗口内在线；后台命令会排队，回到前台再执行。")
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
    }

    // MARK: - FAQ

    @ViewBuilder
    private var faqContent: some View {
        switch feature {
        case .clipboard:
            Text("华为没有新剪贴板：确认 BLE 已连接、已收到华为端点，且 18082 推送可达；失败会走 BLE/relay 兜底。")
            Text("iOS 后台读不到：非越狱 iOS 没有后台静默读取剪贴板的公开 API；需要打开一次星河桥或使用 Shortcuts 通知自动化。")
        case .continuity:
            Text("华为没有卡片：确认 BLE 已连接、华为端点已收到，且 18081 推送未被防火墙拦截。")
            Text("分享失败不算成功：记录会留在 App Group，华为重新在线后主 App 会自动重试。")
        case .files:
            Text("华为连不上 18083：确认星河桥前台、同一 Wi-Fi/热点、端口 18083、Token 正确，且文管功能已开启。")
            Text("iPhone 文件 App 看不到华为：FileProvider 挂载在 iOS 27 上仍可能失败；优先用华为端浏览 iPhone。")
        case .gallery:
            Text("华为看不到相册：确认 18080 已监听、照片权限为完全访问、两端在同一网络。")
            Text("只显示部分照片：到 iOS 设置 → 星河桥 → 照片改为“完全访问”。")
        case .calendar:
            Text("华为连不上 18084：确认星河桥前台、同一 WiFi/热点、端口 18084，且日程功能已开启。")
            Text("日程没写进去：确认日历权限已允许；iOS 17+ 用仅写权限即可，iOS 16 需完全访问。")
        case .agent:
            Text("Siri 没反应：确认控制中心已开启 Siri 指令、relay 配置完整、华为 BLELive 前台在线。")
            Text("华为只振动不弹通知：这台设备可能没有系统通知权限，应用内提示和振动仍是有效反馈。")
        }
    }
}

struct Stage0InfoView: View {
    var body: some View {
        List {
            Section("阶段 0 测试") {
                Text("阶段 0 是“锁屏后台 BLE 唤醒”的验收工具，不是日常功能。")
                Text("iPhone 端只需要保持星河桥蓝牙保活；具体连接、触发和矩阵由华为 BLELive 的阶段 0 页面执行。")
                Text("已知结论：10 分钟锁屏矩阵未通过，不能把“碰一碰”当成已交付能力。")
                    .foregroundStyle(.orange)
            }
            Section("现在怎么做") {
                Text("1. 两端先连接蓝牙。")
                Text("2. 华为 BLELive → 阶段 0 测试 → 连接 iPhone。")
                Text("3. 按页面提示启动常温或低电量矩阵，期间不要点亮 iPhone。")
            }
        }
        .navigationTitle("阶段 0 测试")
    }
}
