import SwiftUI
import UIKit

/// 二维码按功能拆分：接续 18081、剪贴板 18082、图库 18080、文管 18083。
enum XingheConnectFeature: String, CaseIterable, Identifiable, Hashable {
    case continuity
    case clipboard
    case gallery
    case files
    case calendar

    var id: String { rawValue }

    var title: String {
        switch self {
        case .continuity: return "接续"
        case .clipboard: return "剪贴板"
        case .gallery: return "图库"
        case .files: return "文管"
        case .calendar: return "日程"
        }
    }

    var port: UInt16 {
        switch self {
        case .continuity: return FileBridgeServer.continuityPort
        case .clipboard: return FileBridgeServer.clipboardPort
        case .gallery: return GalleryServer.shared.port
        case .files: return FileBridgeServer.filesPort
        case .calendar: return CalendarBridgeServer.port
        }
    }

    var systemImage: String {
        switch self {
        case .continuity: return "arrow.triangle.branch"
        case .clipboard: return "doc.on.clipboard"
        case .gallery: return "photo.on.rectangle.angled"
        case .files: return "folder.badge.gearshape"
        case .calendar: return "calendar.badge.plus"
        }
    }

    /// Only iPhone-hosted features have a meaningful iPhone QR. Continuity and
    /// clipboard are hosted by Huawei on 18081/18082 and use the BLE endpoint.
    static let displayed: [XingheConnectFeature] = [.gallery, .files, .calendar]
}

enum XingheConnectQR {
    static func url(
        feature: XingheConnectFeature,
        ip: String,
        token: String,
        deviceId: String
    ) -> String {
        "xhbr://connect?v=3&feature=\(feature.rawValue)&port=\(feature.port)" +
            "&ip=\(ip)&t=\(token)&id=\(deviceId)"
    }
}

/// 一张功能专用的二维码卡片。每个功能始终显示自己的 QR，不再用 Picker 切换。
struct FeatureQRCard: View {
    let feature: XingheConnectFeature
    let ip: String
    let token: String
    let deviceId: String
    var compact: Bool = false

    @State private var copied = false

    private var url: String {
        XingheConnectQR.url(
            feature: feature,
            ip: ip,
            token: token,
            deviceId: deviceId
        )
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: feature.systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(XHPalette.primaryBlue)
                    .frame(width: 30, height: 30)
                    .background(XHPalette.primaryBlue.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(feature.title)二维码")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(XHPalette.text)
                    Text("端口 \(feature.port) · 华为扫这张码")
                        .font(.system(size: 11))
                        .foregroundStyle(XHPalette.secondaryText)
                }
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white)
                    .frame(
                        width: compact ? 168 : 218,
                        height: compact ? 168 : 218
                    )
                QRCodeView(text: url)
                    .frame(
                        width: compact ? 148 : 190,
                        height: compact ? 148 : 190
                    )
            }

            Text(url)
                .font(.system(size: compact ? 8.5 : 10.5, design: .monospaced))
                .foregroundStyle(XHPalette.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Button {
                UIPasteboard.general.string = url
                copied = true
            } label: {
                Text(copied ? "已复制" : "复制\(feature.title)连接码")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(XHPalette.primaryBlue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(XHPalette.primaryBlue.opacity(0.10))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(compact ? 12 : 16)
        .glassCard(radius: 20)
    }
}

/// 蓝牙保活是所有功能的前置条件。这个页面先讲清楚怎么连，
/// 再按功能给华为端二维码补齐各自的局域网端口。
struct ConnectHuaweiView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var notifications: NotificationCoordinator
    @ObservedObject private var bluetooth = XingheBLE.shared
    @Environment(\.dismiss) private var dismiss

    private var connected: Bool {
        bluetooth.connectedCount > 0
    }

    private var ip: String {
        FileBridgeServer.shared.currentIPAddress()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                introCard
                statusCard
                stepsCard
                qrCards
                directCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 28)
        }
        .background(
            LinearGradient(
                colors: [XHPalette.backgroundTop, XHPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .navigationTitle("连接华为")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("先连接蓝牙，再开启功能")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(XHPalette.text)
            Text("蓝牙保活是底座。星河桥打开后会自动广播；华为 BLELive 打开后会扫描并连接。连接成功后再去控制中心开启具体功能。")
                .font(.system(size: 14))
                .foregroundStyle(XHPalette.secondaryText)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(connected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(connected ? "蓝牙已连接" : "等待华为连接")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(XHPalette.text)
                Spacer()
                Text("\(bluetooth.connectedCount) 台")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(connected ? Color.green : Color.orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        (connected ? Color.green : Color.orange).opacity(0.12)
                    )
                    .clipShape(Capsule())
            }

            Text(bluetooth.status)
                .font(.system(size: 13))
                .foregroundStyle(XHPalette.secondaryText)

            Text("通知权限：\(notifications.authorizationStatus)")
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)

            if !notifications.scheduleMessage.isEmpty {
                Text(notifications.scheduleMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(XHPalette.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接步骤")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(XHPalette.text)

            step(1, "iPhone 打开星河桥", "允许蓝牙和通知。星河桥会自动广播 XHBR，不需要先点“我要发送”。")
            step(2, "华为打开 BLELive", "允许蓝牙。BLELive 会扫描并连接最近的星河桥。")
            step(3, "等到“蓝牙已连接”", "连接成功后，首页的蓝牙保活会变绿；这时才去开启剪贴板、接续、文管、图库或 Siri。")
            step(4, "按方向扫码", "图库 18080、文管 18083 由 iPhone 监听并生成二维码；接续 18081、剪贴板 18082 由华为监听，走 BLE 自动端点，不需要扫 iPhone 码。")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private func step(_ index: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(XHPalette.primaryBlue))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(XHPalette.text)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(XHPalette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var qrCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("图库 / 文管二维码")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(XHPalette.text)
            Text("图库 18080、文管 18083 由 iPhone 监听，所以由 iPhone 生成二维码。接续 18081、剪贴板 18082 由华为监听，走 BLE 自动端点，不再生成会指错方向的 iPhone 码。")
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(XingheConnectFeature.displayed) { feature in
                FeatureQRCard(
                    feature: feature,
                    ip: ip,
                    token: FileBridgeServer.shared.token,
                    deviceId: settings.deviceId
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var directCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网入口")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XHPalette.text)
            directRow("IP", ip)
            directRow("接续（华为监听）", "18081")
            directRow("剪贴板（华为监听）", "18082")
            directRow("分布式图库（iPhone 监听）", "18080")
            directRow("分布式文管（iPhone 监听）", "18083")
            directRow("Token", FileBridgeServer.shared.token)
            Text("如果二维码里的 IP 是“-”，先打开任意一个网络功能，或者让 iPhone 连上 Wi-Fi/热点后再进入本页。")
                .font(.system(size: 11))
                .foregroundStyle(XHPalette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassCard(radius: 20)
    }

    private func directRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(XHPalette.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XHPalette.text)
                .textSelection(.enabled)
        }
    }
}
