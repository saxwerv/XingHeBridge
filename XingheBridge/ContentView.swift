import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

// MARK: - 二维码

struct QRCodeView: View {
    let text: String

    var body: some View {
        Group {
            if let image = QRCodeView.makeImage(text) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white)
            }
        }
    }

    static func makeImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - 调色板

enum XHPalette {
    static let text = Color(hex: 0x111114)
    static let secondaryText = Color(hex: 0x8A8F99)
    static let iconBlue = Color(hex: 0x2C6BFF)
    static let primaryBlue = Color(hex: 0x2B57F5)
    static let backgroundTop = Color(hex: 0xE9F1FD)
    static let backgroundBottom = Color(hex: 0xF7FAFE)
    static let glowBlue = Color(hex: 0xC9DCFB)
    static let tabSelection = Color(hex: 0xAFC3E0)
    static let phoneOutline = Color(hex: 0x3A3F4A)
    static let phoneScreen = Color(hex: 0xEDF2FC)
    static let lineBlue = Color(hex: 0xC5D6F7)
    static let shadowBlue = Color(hex: 0x8FA6C6)
}

private extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let red = Double((hex >> 16) & 0xFF) / 255
        let green = Double((hex >> 8) & 0xFF) / 255
        let blue = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

// MARK: - 通用样式

private struct GradientBackground: View {
    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [XHPalette.backgroundTop, XHPalette.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )

                Circle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: geo.size.width * 0.95, height: geo.size.width * 0.95)
                    .blur(radius: 90)
                    .offset(x: -geo.size.width * 0.34, y: -geo.size.height * 0.22)

                Circle()
                    .fill(XHPalette.glowBlue.opacity(0.8))
                    .frame(width: geo.size.width * 0.9, height: geo.size.width * 0.9)
                    .blur(radius: 100)
                    .offset(x: geo.size.width * 0.44, y: -geo.size.height * 0.14)

                Circle()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: geo.size.width * 1.05, height: geo.size.width * 1.05)
                    .blur(radius: 120)
                    .offset(x: -geo.size.width * 0.22, y: geo.size.height * 0.44)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

struct GlassCardModifier: ViewModifier {
    var radius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(Color.white.opacity(0.8), lineWidth: 0.8)
            )
            .shadow(color: XHPalette.shadowBlue.opacity(0.10), radius: 18, x: 0, y: 10)
    }
}

extension View {
    func glassCard(radius: CGFloat = 18) -> some View {
        modifier(GlassCardModifier(radius: radius))
    }
}

// MARK: - 主 Tab

private enum MainTab: Hashable {
    case fileTransfer
    case link

    var title: String {
        switch self {
        case .fileTransfer: return "文件互传"
        case .link: return "双机互联"
        }
    }
}

// MARK: - 根视图

struct ContentView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var relay: RelayClient
    @EnvironmentObject private var notifications: NotificationCoordinator
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject private var bluetooth = XingheBLE.shared
    @ObservedObject private var modules = ModuleManager.shared
    @ObservedObject private var fileServer = FileBridgeServer.shared
    @ObservedObject private var gallery = GalleryServer.shared

    @State private var tab: MainTab = .fileTransfer
    @State private var showSettings = false
    @State private var showAddDevice = false
    @State private var bluetoothStarting = false

    @State private var testBusy = false
    @State private var testResult = ""

    @State private var toastText = ""
    @State private var toastVisible = false
    @State private var toastID = 0

    var body: some View {
        ZStack {
            GradientBackground()

            GeometryReader { proxy in
                VStack(spacing: 0) {
                    header
                    content(size: proxy.size)
                    tabBar(width: proxy.size.width)
                        .padding(.bottom, 8)
                }
            }
        }
        .overlay(alignment: .bottom) { toastLayer }
        .preferredColorScheme(.light)
        .onOpenURL { url in
            notifications.recordOpenedURL(url)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                relay.setForeground(true)
                Task { await notifications.refreshAuthorization() }
            case .background:
                relay.setForeground(false)
            default:
                break
            }
        }
        .task {
            await notifications.refreshAuthorization()
            await startReceivingIfNeeded()
        }
        .sheet(isPresented: $showSettings) {
            settingsSheet
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showAddDevice) {
            NavigationStack {
                ConnectHuaweiView()
                    .environmentObject(settings)
                    .environmentObject(notifications)
            }
        }
    }

    // MARK: 顶部标题

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tab.title)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(XHPalette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if tab == .fileTransfer {
                    Text(deviceName)
                        .font(.system(size: 15))
                        .foregroundStyle(XHPalette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            Button {
                showSettings = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x1B1B1F))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white.opacity(0.3)))
                    .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    // MARK: 页面内容

    private func content(size: CGSize) -> some View {
        ZStack {
            if tab == .fileTransfer {
                fileTransferPage(size: size)
            } else {
                linkPage(size: size)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: tab)
    }

    // MARK: 文件互传页

    private func fileTransferPage(size: CGSize) -> some View {
        let extraForDeviceRow: CGFloat = bluetooth.connectedCount > 0 ? 42 : 0
        let available = max(150, size.height - 340 - extraForDeviceRow)
            let radarSize = min(size.width * 0.74, available)

        return VStack(spacing: 0) {
            Spacer(minLength: 4)

            radar(size: radarSize)

            Spacer(minLength: 10)

            sendButton(width: size.width * 0.50)

            Spacer().frame(height: 22)

            discoverCard

            Spacer().frame(height: 10)

            Spacer().frame(height: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func radar(size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.35))
                .overlay(Circle().stroke(Color.white.opacity(0.70), lineWidth: 1))
                .frame(width: size, height: size)

            Circle()
                .fill(Color.white.opacity(0.20))
                .frame(width: size * 0.55, height: size * 0.55)

            // 持续向外扩散的波纹（三条错开相位，2.8 秒一轮）
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let now = context.date.timeIntervalSinceReferenceDate
                ZStack {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = (now / 2.8 + Double(index) / 3.0)
                            .truncatingRemainder(dividingBy: 1.0)
                        Circle()
                            .stroke(Color.white.opacity(0.9 * (1.0 - phase)), lineWidth: 1.6)
                            .frame(width: size * 0.30, height: size * 0.30)
                            .scaleEffect(1.0 + phase * 2.3)
                    }
                }
                .frame(width: size, height: size)
            }

            // 中心圆轻微呼吸
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let now = context.date.timeIntervalSinceReferenceDate
                let breath = 1.0 + 0.035 * sin(now * 2.0 * Double.pi / 2.8)
                Circle()
                    .fill(Color.white.opacity(0.55))
                    .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1))
                    .frame(width: size * 0.30, height: size * 0.30)
                    .scaleEffect(breath)
            }

            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(XHPalette.iconBlue)
                .shadow(color: XHPalette.iconBlue.opacity(0.25), radius: 12)
        }
        .frame(width: size, height: size)
        .frame(maxWidth: .infinity)
    }

    private func sendButton(width: CGFloat) -> some View {
        Button {
            showAddDevice = true
        } label: {
            Text("我要发送")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: width, height: 48)
                .background(Capsule(style: .continuous).fill(XHPalette.primaryBlue))
        }
        .buttonStyle(.plain)
    }

    private var discoverCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("可发现以下设备：")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(XHPalette.text)

                Spacer(minLength: 4)

                Button {
                    showAddDevice = true
                } label: {
                    Text("找不到设备?")
                        .font(.system(size: 14))
                        .foregroundStyle(XHPalette.iconBlue)
                }
                .buttonStyle(.plain)
            }

            if bluetooth.connectedCount > 0 {
                connectedDeviceRow
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("1. 对方版本：需 HarmonyOS 6.0.0.112 及以上")
                Text("2. 对方需在控制中心将华为分享设置成“所有人可见”")
            }
            .font(.system(size: 13.5))
            .foregroundStyle(XHPalette.secondaryText)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 17)
        .padding(.vertical, 16)
        .glassCard(radius: 18)
        .padding(.horizontal, 20)
    }

    private var connectedDeviceRow: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.9))
                Image(systemName: "iphone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(XHPalette.iconBlue)
            }
            .frame(width: 28, height: 28)
            .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))

            Text("华为手机 · 已连接")
                .font(.system(size: 15))
                .foregroundStyle(XHPalette.text)

            Spacer(minLength: 8)

            Circle()
                .fill(Color(hex: 0x34C759))
                .frame(width: 8, height: 8)
        }
        .padding(.top, 2)
        .padding(.bottom, 2)
    }

    // MARK: 双机互联页

    private func linkPage(size: CGSize) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            linkCard(size: size)
                .padding(.top, 26)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func linkCard(size: CGSize) -> some View {
        let cardWidth = max(280, size.width - 36)
        let buttonWidth = cardWidth * 0.78

        return VStack(spacing: 0) {
            LinkIllustration()

            Text("与华为手机互联")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(XHPalette.text)
                .padding(.top, 22)

            Text("互联后体验消息流转，查找设备，共享网络等功能，设备间互传文件无需保持前台。")
                .font(.system(size: 15))
                .foregroundStyle(XHPalette.secondaryText)
                .multilineTextAlignment(.center)
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .padding(.horizontal, 6)

            Button {
                showAddDevice = true
            } label: {
                Text("添加设备")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: buttonWidth, height: 56)
                    .background(Capsule(style: .continuous).fill(XHPalette.primaryBlue))
            }
            .buttonStyle(.plain)
            .padding(.top, 40)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .glassCard(radius: 28)
        .padding(.horizontal, 18)
    }

    // MARK: 底部 Tab

    private func tabBar(width: CGFloat) -> some View {
        let barWidth = width * 0.52
        let itemWidth = (barWidth - 12) / 2

        return HStack(spacing: 0) {
            tabItem(.fileTransfer, width: itemWidth)
            tabItem(.link, width: itemWidth)
        }
        .padding(6)
        .frame(width: barWidth, height: 58)
        .background(Capsule(style: .continuous).fill(Color.white.opacity(0.55)))
        .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.85), lineWidth: 0.8))
        .shadow(color: XHPalette.shadowBlue.opacity(0.16), radius: 20, x: 0, y: 10)
    }

    private func tabItem(_ item: MainTab, width: CGFloat) -> some View {
        let active = tab == item

        return Button {
            guard tab != item else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                tab = item
            }
        } label: {
            ZStack {
                if active {
                    Capsule(style: .continuous)
                        .fill(XHPalette.tabSelection.opacity(0.45))
                        .frame(width: width * 0.9, height: 50)
                        .transition(.opacity)
                }

                VStack(spacing: 3) {
                    TabIcon(item: item, active: active)
                        .frame(width: 26, height: 26)

                    Text(item.title)
                        .font(.system(size: 11, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? XHPalette.iconBlue : XHPalette.text)
                }
            }
            .frame(width: width, height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 轻提示

    private var toastLayer: some View {
        VStack {
            Spacer()

            if toastVisible {
                Text(toastText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(XHPalette.text)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(Capsule(style: .continuous).fill(Color.black.opacity(0.12)))
                    .overlay(Capsule(style: .continuous).stroke(Color.white.opacity(0.7), lineWidth: 0.8))
                    .padding(.bottom, 92)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: toastVisible)
        .task(id: toastID) {
            guard toastVisible else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                toastVisible = false
            }
        }
    }

    private func presentToast(_ text: String) {
        toastText = text
        toastID += 1
        withAnimation(.easeOut(duration: 0.22)) {
            toastVisible = true
        }
    }

    // MARK: - 设置页

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(bluetooth.connectedCount > 0 ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                bluetooth.connectedCount > 0
                                    ? "蓝牙保活 · 已连接"
                                    : "蓝牙保活 · 等待连接"
                            )
                            .font(.system(size: 15, weight: .semibold))
                            Text(bluetooth.status)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        if let active = modules.activeFeature {
                            Text("\(active.title) · \(modules.isPreciselyRunning(active) ? "运行中" : "未就绪")")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(
                                    modules.isPreciselyRunning(active) ? Color.green : Color.orange
                                )
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    (modules.isPreciselyRunning(active) ? Color.green : Color.orange)
                                        .opacity(0.10)
                                )
                                .clipShape(Capsule())
                        }
                    }
                    LabeledContent("本机实际监听", value: localListeningText)
                    LabeledContent("华为接收端", value: huaweiReceiversText)
                } header: {
                    Text("连接状态")
                } footer: {
                    Text("蓝牙保活是底座。冷启动只开蓝牙，不自动恢复上次功能。")
                }

                Section {
                    ForEach(FeatureModule.allCases) { feature in
                        NavigationLink {
                            FeatureDetailView(feature: feature)
                        } label: {
                            FeatureRow(feature: feature)
                        }
                    }

                    if modules.activeFeature != nil {
                        Button("停止当前功能", role: .destructive) {
                            Task { await modules.deactivate() }
                        }
                    }
                } header: {
                    Text("功能中心")
                } footer: {
                    Text("一次只运行一个功能。切换会先停止旧功能并释放端口，再启动新功能。")
                }

                Section("设备与连接") {
                    NavigationLink {
                        ConnectHuaweiView()
                    } label: {
                        Label("连接华为 / 二维码", systemImage: "qrcode")
                    }
                    LabeledContent("本机名称", value: deviceName)
                    LabeledContent("本机型号", value: hardwareModel)
                    LabeledContent(
                        "系统版本",
                        value: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
                    )
                    LabeledContent("通知权限", value: notifications.authorizationStatus)
                    LabeledContent("构建", value: buildFingerprint)
                    DisclosureGroup("连接医生") {
                        Text(interfaceCandidatesText)
                            .font(.system(size: 11).monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("热点优先 bridge，同 Wi‑Fi 使用 en0；蜂窝和虚拟接口不参与。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Section("高级") {
                    NavigationLink {
                        Stage0InfoView()
                    } label: {
                        Label("阶段 0 测试", systemImage: "testtube.2")
                    }
                    DisclosureGroup("通知点按结果") {
                        openResultCard
                    }
                    DisclosureGroup("通知与旧版中转") {
                        statusCard
                        relayConfigCard
                        acceptanceCard
                        lastEventCard
                        apnsCard
                    }
                }

                Section {
                    footer
                }
            }
            .navigationTitle("星河桥控制中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        showSettings = false
                    }
                }
            }
        }
    }

    // MARK: - 旧版中转各区块（逻辑保持不变）

    private var statusCard: some View {
        card {
            HStack(alignment: .center, spacing: 12) {
                Circle()
                    .fill(relay.isConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 3) {
                    Text(relay.status)
                        .font(.headline)
                    Text("传输：\(relay.transport) · 已收 \(relay.eventsReceived) 条")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Text(notifications.authorizationStatus)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.12))
                    .clipShape(Capsule())
            }

            if !relay.lastError.isEmpty {
                Text(relay.lastError)
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }
            Text("本地连接依赖 App 进程存活；这不等同于 APNs 后台推送。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private var relayConfigCard: some View {
        card {
            sectionTitle("华为接收端", subtitle: "BLE 自动更新地址；接续推送 18081，剪贴板推送 18082")

            fieldLabel("华为直连地址")
            TextField(
                "http://192.168.43.1:18081",
                text: $settings.directBaseURL
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .textFieldStyle(.roundedBorder)

            fieldLabel("直连 Token")
            SecureField("xhbr2026", text: $settings.directToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)

            Text("通常无需手填：华为通过 BLE 的 huaweiEndpoint 更新地址。接续固定推送到主机 18081，剪贴板自动使用同一主机的 18082；失败会留在 App Group，BLE 心跳在线时自动重试。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)

            sectionTitle("Relay 配置（备用）", subtitle: "电脑与 iPhone 需在同一局域网")

            fieldLabel("Relay 地址")
            TextField("http://192.168.1.100:8788", text: $settings.relayBaseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textFieldStyle(.roundedBorder)

            fieldLabel("开发 Token")
            SecureField("与 relay 的 RELAY_TOKEN 一致", text: $settings.token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)

            fieldLabel("Device ID")
            TextField("iphone-demo", text: $settings.deviceId)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)

            HStack {
                Button(relay.isConnected ? "重新连接" : "连接 Relay") {
                    relay.start(settings: settings)
                    Task { await notifications.refreshAuthorization() }
                }
                .buttonStyle(.borderedProminent)

                Button("断开") {
                    relay.stop()
                }
                .buttonStyle(.bordered)

                Spacer()

                Text(settings.isConfigured ? "配置完整" : "待配置")
                    .font(.caption)
                    .foregroundStyle(settings.isConfigured ? Color.green : Color.orange)
            }

            Text("Token 为开发方便保存在 UserDefaults；正式版应改用 Keychain。仓库不含任何真实密钥。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private var acceptanceCard: some View {
        card {
            sectionTitle("1. 验收闭环", subtitle: "默认使用 bridge 自己已知的 URL")

            TextField("xinghebridge://open", text: $settings.testTargetURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("Bridge 自测 URL") {
                    settings.testTargetURL = "xinghebridge://open"
                }
                .buttonStyle(.bordered)

                Button("星河占位（未验证）") {
                    settings.testTargetURL = "xinghe://home"
                }
                .buttonStyle(.bordered)
            }

            Text("xinghebridge://open 由本 App 的 Info.plist 注册，可用来验证“通知点按 → 打开 URL”闭环。xinghe://home 只是星河互联的占位示例，真实 scheme 尚未核实。")
                .font(.caption)
                .foregroundStyle(Color.secondary)

            Button {
                Task { await sendTestNotification() }
            } label: {
                HStack {
                    if testBusy {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(testBusy ? "正在发送…" : "经 Relay 发送本机测试通知")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(testBusy)

            if !testResult.isEmpty {
                Text(testResult)
                    .font(.caption)
                    .foregroundStyle(testResult.contains("失败") ? Color.red : Color.secondary)
            }

            Button("请求通知权限") {
                Task { await notifications.requestAuthorization() }
            }
            .buttonStyle(.bordered)

            if !notifications.scheduleMessage.isEmpty {
                Text(notifications.scheduleMessage)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    private var lastEventCard: some View {
        card {
            sectionTitle("最近事件", subtitle: "bridge 真正收到的结构化内容")
            if let event = relay.lastEvent {
                Text(event.title)
                    .font(.headline)
                Text(event.body)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                Text("eventId: \(event.eventId)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Text("targetURL: \(event.targetURL)")
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.blue)
                    .textSelection(.enabled)
                if let date = relay.lastEventAt {
                    Text(date.formatted(date: .abbreviated, time: .standard))
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            } else {
                Text("还没有收到事件。先在华为端点击“发送通知到 iPhone”，或使用上面的本机测试。")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
            }
            if let scheduled = notifications.lastScheduledEvent {
                Divider()
                Text("最近排程：\(scheduled.title)（\(scheduled.eventId)）")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    private var openResultCard: some View {
        card {
            sectionTitle("通知点按结果", subtitle: "失败会明确显示在这里")
            Text(notifications.lastOpenMessage)
                .font(.subheadline)
                .foregroundStyle(notifications.lastOpenFailed ? Color.red : Color.primary)
            Text("如果是星河真实 scheme 失败，请核对 App 官方来源；Universal Link 还要求 Associated Domains 配置匹配。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private var apnsCard: some View {
        card {
            sectionTitle("APNs 推送", subtitle: "App 没打开也能由系统弹出通知")
            Text("首次允许通知后会向 APNs 取 device token 并上报 relay。之后华为点“发送远程通知”，relay 用团队 .p8 发可见 alert，锁屏、通知中心都会显示；App 上滑杀掉也照样收到。静默推送不在此列。")
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Button("重新注册 APNs") {
                UIApplication.shared.registerForRemoteNotifications()
            }
            .buttonStyle(.bordered)
            Text(notifications.pushStatus)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            if !notifications.pushToken.isEmpty {
                Text("完整 token：\(notifications.pushToken)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
            }
            Text("免费个人开发者团队没有 Push Notifications 能力，注册会直接失败并显示原因；需要付费团队并在 App ID 上开启该能力。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private var footer: some View {
        Text("Demo only · 华为 → relay → iOS 本地通知 → 点按 targetURL。星河互联真实 URL Scheme / Universal Link 未验证，不能用本 Demo 推断其官方配置。")
            .font(.caption2)
            .foregroundStyle(Color.secondary)
    }

    // MARK: - 设备信息

    private var deviceName: String {
        let table: [String: String] = [
            "iPhone16,1": "iPhone 15 Pro",
            "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,1": "iPhone 16 Pro",
            "iPhone17,2": "iPhone 16 Pro Max",
            "iPhone15,2": "iPhone 14 Pro",
            "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone15,4": "iPhone 15",
            "iPhone15,5": "iPhone 15 Plus"
        ]
        if let mapped = table[hardwareIdentifier] {
            return mapped
        }
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
    }

    private var hardwareIdentifier: String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        return mirror.children.reduce(into: "") { partial, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            partial.append(Character(UnicodeScalar(UInt8(value))))
        }
    }

    private var hardwareModel: String {
        let identifier = hardwareIdentifier
        return identifier.isEmpty ? UIDevice.current.model : "\(UIDevice.current.model) (\(identifier))"
    }

    private var buildFingerprint: String {
        Bundle.main.object(
            forInfoDictionaryKey: "XHBRBuildFingerprint"
        ) as? String ?? "-"
    }

    private var localListeningText: String {
        var parts: [String] = []
        if let port = fileServer.listeningPort {
            let scopes = fileServer.listeningScopes
                .map(\.rawValue)
                .sorted()
                .joined(separator: ",")
            parts.append(scopes.isEmpty ? "\(port)" : "\(port)（\(scopes)）")
        }
        if gallery.running, gallery.port == 18080 {
            parts.append("18080（gallery）")
        }
        return parts.isEmpty ? "未监听" : parts.joined(separator: " · ")
    }

    private var huaweiReceiversText: String {
        let config = ContinuityConfig.load()
        guard bluetooth.connectedCount > 0,
              config.isDirectConfigured,
              let components = URLComponents(
                  string: config.normalizedDirectBaseURL
              ),
              let host = components.host else {
            return "等待 Huawei endpoint"
        }
        return "接续 \(host):18081 · 剪贴板 \(host):18082"
    }

    private var interfaceCandidatesText: String {
        let rows = fileServer.networkAddressCandidates().map(\.label)
        return rows.isEmpty ? "无可用局域网接口" : rows.joined(separator: "\n")
    }

    // MARK: - 启动与动作

    @MainActor
    private func startReceivingIfNeeded() async {
        _ = await notifications.requestAuthorization()
        guard !bluetooth.started, !bluetoothStarting else { return }
        bluetoothStarting = true
        defer { bluetoothStarting = false }
        bluetooth.start()
    }

    @MainActor
    private func sendTestNotification() async {
        guard !testBusy else { return }
        testBusy = true
        testResult = ""
        defer { testBusy = false }
        do {
            testResult = try await relay.sendTestNotification(
                settings: settings,
                targetURL: settings.testTargetURL
            )
        } catch {
            testResult = "发送失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 小组件

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.secondary)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - 底部 Tab 图标

private struct TabIcon: View {
    let item: MainTab
    let active: Bool

    var body: some View {
        Group {
            if item == .fileTransfer {
                Image(systemName: "arrow.left.arrow.right.circle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(active ? XHPalette.iconBlue : XHPalette.text)
            } else {
                TwoPhoneGlyph(color: active ? XHPalette.iconBlue : XHPalette.text)
            }
        }
    }
}

private struct TwoPhoneGlyph: View {
    var color: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(Color.white)
                .overlay(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .stroke(color, lineWidth: 2)
                )
                .frame(width: 11, height: 21)
                .offset(x: 4.5, y: -2)

            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(color)
                .overlay(
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.white)
                        .padding(2)
                )
                .frame(width: 11, height: 21)
                .offset(x: -4.5, y: 2)
        }
        .frame(width: 26, height: 26)
    }
}

// MARK: - 双机互联插图

private struct LinkIllustration: View {
    var body: some View {
        GeometryReader { geo in
            let scale = min(1, geo.size.width / 340)

            canvas
                .frame(width: 340, height: 300)
                .scaleEffect(scale)
                .frame(width: geo.size.width, height: 300)
        }
        .frame(height: 300)
    }

    private var canvas: some View {
        ZStack {
            backPhone
                .offset(x: 61, y: 0)

            frontPhone
                .offset(x: -21, y: 31)

            bubbleCluster
                .offset(x: 4, y: -96)

            messageBarCall
                .offset(x: -59, y: 0)

            messageBarChat
                .offset(x: -67, y: 38)

            messageBarContact
                .offset(x: -75, y: 72)
        }
        .frame(width: 340, height: 300)
    }

    // MARK: 手机

    private var backPhone: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(XHPalette.phoneScreen)

            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(XHPalette.phoneOutline, lineWidth: 3)

            Circle()
                .fill(XHPalette.phoneOutline)
                .frame(width: 8, height: 8)
                .padding(.top, 15)

            VStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { _ in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: 0xDCE8FB))
                            .frame(width: 34, height: 36)
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: 0xDCE8FB))
                            .frame(width: 34, height: 36)
                    }
                }
            }
            .padding(.top, 96)
        }
        .frame(width: 108, height: 232)
        .shadow(color: XHPalette.shadowBlue.opacity(0.18), radius: 12, x: 0, y: 8)
    }

    private var frontPhone: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .fill(Color(hex: 0xF2F6FD))

            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .stroke(XHPalette.phoneOutline, lineWidth: 3)

            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(XHPalette.phoneOutline)
                .frame(width: 46, height: 10)
                .padding(.top, 15)
        }
        .frame(width: 112, height: 238)
        .shadow(color: XHPalette.shadowBlue.opacity(0.22), radius: 14, x: 0, y: 10)
    }

    // MARK: 气泡

    private var bubbleCluster: some View {
        ZStack {
            Circle()
                .trim(from: 0.52, to: 0.98)
                .stroke(XHPalette.iconBlue.opacity(0.10), style: StrokeStyle(lineWidth: 12, lineCap: .round))
                .frame(width: 150, height: 150)
                .rotationEffect(.degrees(-32))
                .offset(x: -2, y: 6)

            Circle()
                .fill(Color.white.opacity(0.55))
                .frame(width: 9, height: 9)
                .offset(x: -54, y: 14)

            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 30, height: 30)
                .overlay(
                    Image(systemName: "bubble.left.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(XHPalette.iconBlue)
                )
                .offset(x: -36, y: 6)

            Circle()
                .fill(XHPalette.iconBlue)
                .frame(width: 42, height: 42)
                .overlay(
                    Image(systemName: "phone.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.white)
                )
                .shadow(color: XHPalette.iconBlue.opacity(0.28), radius: 10, x: 0, y: 5)
                .offset(x: -4, y: -8)

            Circle()
                .fill(Color.white)
                .frame(width: 34, height: 34)
                .overlay(
                    Image(systemName: "bell.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(XHPalette.iconBlue)
                )
                .offset(x: 40, y: 6)

            Circle()
                .fill(Color.white.opacity(0.55))
                .frame(width: 7, height: 7)
                .offset(x: 60, y: 20)
        }
    }

    // MARK: 消息条

    private var messageBarCall: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                messageLine(width: 50)
                messageLine(width: 36)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(Color(hex: 0xE34B3F))
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white)
                    )

                Circle()
                    .fill(Color(hex: 0x4CAF50))
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: "phone.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white)
                    )
            }
        }
        .padding(.horizontal, 13)
        .frame(width: 106, height: 48)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color.white)
        )
        .shadow(color: XHPalette.shadowBlue.opacity(0.20), radius: 8, x: 0, y: 4)
    }

    private var messageBarChat: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(XHPalette.iconBlue)
                .frame(width: 30, height: 30)
                .overlay(
                    Image(systemName: "bubble.left.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white)
                )

            VStack(alignment: .leading, spacing: 6) {
                messageLine(width: 42)
                messageLine(width: 26)
            }
        }
        .padding(.horizontal, 11)
        .frame(width: 98, height: 44)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white)
        )
        .shadow(color: XHPalette.shadowBlue.opacity(0.20), radius: 8, x: 0, y: 4)
    }

    private var messageBarContact: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(XHPalette.iconBlue)
                .frame(width: 24, height: 24)
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.9), lineWidth: 2)
                        .frame(width: 10, height: 10)
                )

            VStack(alignment: .leading, spacing: 5) {
                messageLine(width: 38)
                messageLine(width: 24)
            }
        }
        .padding(.horizontal, 11)
        .frame(width: 82, height: 38)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white)
        )
        .shadow(color: XHPalette.shadowBlue.opacity(0.20), radius: 8, x: 0, y: 4)
    }

    private func messageLine(width: CGFloat) -> some View {
        Capsule(style: .continuous)
            .fill(XHPalette.lineBlue)
            .frame(width: width, height: 6)
    }
}

// MARK: - 添加设备页

private struct NearbyDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let detail: String
}

private struct AddDeviceView: View {
    @ObservedObject var bluetooth: XingheBLE
    var onConfirm: () -> Void

    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?
    @State private var showHelp = false

    private var devices: [NearbyDevice] {
        guard bluetooth.connectedCount > 0 else { return [] }
        return [
            NearbyDevice(id: "ble-connected", name: "华为手机", detail: "已通过蓝牙连接")
        ]
    }

    var body: some View {
        ZStack {
            GradientBackground()

            VStack(spacing: 0) {
                header

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        scanCard

                        Text("选择附近互联设备")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(XHPalette.secondaryText)
                            .padding(.top, 8)

                        if devices.isEmpty {
                            emptyRow
                        } else {
                            ForEach(devices) { device in
                                deviceRow(device)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }

                bottomBar
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            if selectedID == nil {
                selectedID = devices.first?.id
            }
        }
        .onChange(of: bluetooth.connectedCount) { _ in
            if selectedID == nil {
                selectedID = devices.first?.id
            }
        }
    }

    private var scanCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("一功能一码，华为在对应功能页扫码")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(XHPalette.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)

            ForEach(XingheConnectFeature.displayed) { feature in
                FeatureQRCard(
                    feature: feature,
                    ip: FileBridgeServer.shared.currentIPAddress(),
                    token: FileBridgeServer.shared.token,
                    deviceId: settings.deviceId,
                    compact: true
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
    }

    private var header: some View {
        ZStack {
            Text("添加设备")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(XHPalette.text)

            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(XHPalette.text)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Color.white.opacity(0.3)))
                        .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")

                Spacer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private func deviceRow(_ device: NearbyDevice) -> some View {
        let selected = selectedID == device.id

        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedID = device.id
            }
        } label: {
            HStack(spacing: 16) {
                deviceAvatar(active: selected)

                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name)
                        .font(.system(size: 20))
                        .foregroundStyle(XHPalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(device.detail)
                        .font(.system(size: 13))
                        .foregroundStyle(XHPalette.secondaryText)
                }

                Spacer(minLength: 8)

                selectionDot(selected: selected)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity)
            .frame(height: 100)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .glassCard(radius: 22)
        }
        .buttonStyle(.plain)
    }

    private var emptyRow: some View {
        HStack(spacing: 16) {
            deviceAvatar(active: false)

            VStack(alignment: .leading, spacing: 4) {
                Text("暂未发现附近设备")
                    .font(.system(size: 20))
                    .foregroundStyle(XHPalette.text)

                Text("请确认对方已开启蓝牙，并把华为分享设为“所有人可见”")
                    .font(.system(size: 13))
                    .foregroundStyle(XHPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            selectionDot(selected: false)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .glassCard(radius: 22)
    }

    private func deviceAvatar(active: Bool) -> some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.92))

            Image(systemName: "iphone")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(active ? XHPalette.iconBlue : XHPalette.text.opacity(0.8))
        }
        .frame(width: 64, height: 64)
        .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private func selectionDot(selected: Bool) -> some View {
        ZStack {
            if selected {
                Circle()
                    .fill(XHPalette.iconBlue)
                    .frame(width: 26, height: 26)

                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white)
            } else {
                Circle()
                    .stroke(Color(hex: 0xB9BDC6), lineWidth: 1.2)
                    .frame(width: 26, height: 26)
            }
        }
        .frame(width: 26, height: 26)
    }

    private var bottomBar: some View {
        VStack(spacing: 14) {
            if showHelp {
                Text("请让华为手机打开控制中心，把华为分享设为“所有人可见”，并保持蓝牙与 Wi-Fi 开启。")
                    .font(.system(size: 13))
                    .foregroundStyle(XHPalette.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .transition(.opacity)
            }

            Text("与 HarmonyOS 7.0 及以上的同账号华为手机互联\n双端手机需开启蓝牙，实时联网，保持亮屏")
                .font(.system(size: 14))
                .foregroundStyle(XHPalette.text.opacity(0.55))
                .multilineTextAlignment(.center)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                guard selectedID != nil else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showHelp = true
                    }
                    return
                }
                onConfirm()
                dismiss()
            } label: {
                Text("确认")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 60)
                    .background(Capsule(style: .continuous).fill(XHPalette.primaryBlue))
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showHelp.toggle()
                }
            } label: {
                Text("找不到设备?")
                    .font(.system(size: 16))
                    .foregroundStyle(XHPalette.iconBlue)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }
}
