import SwiftUI
import UIKit

struct GallerySection: View {
    @StateObject private var server = GalleryServer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("分布式图库", systemImage: "photo.on.rectangle.angled")
                .font(.headline)

            HStack(spacing: 8) {
                Circle()
                    .fill(server.running ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(server.status)
                    .font(.subheadline)
                    .foregroundStyle(server.running ? Color.green : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                infoRow("相册", "\(server.albumCount) 个")
                infoRow("照片/视频", "\(server.photoCount) 项")
                infoRow("权限", server.authStatus)
                infoRow("变更 token", server.changeToken)
                infoRow("变更事件", server.lastChangeSummary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("服务地址")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(pingAddress)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .textSelection(.enabled)
            }

            Text("Token: \(server.token)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Text(server.running
                 ? "服务由控制中心的“分布式图库”功能管理。"
                 : "请先在控制中心开启“分布式图库”，18080 才会监听。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("按需访问：PhotoKit 变化只生成 gallery.changed 小事件；缩略图和原图仅在华为点开图库或照片时通过 18080 请求。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if server.authStatus == "仅部分照片" {
                Text("仅部分照片：请到 设置 → 星河桥 → 照片 选择「完全访问」")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }

            if !server.lastRequest.isEmpty {
                Text("最近请求：\(server.lastRequest)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Text("保持本 App 在前台才能提供图库服务。华为手机连上本机热点或同一 Wi-Fi 后，用它显示的地址访问。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task { await server.refreshCounts() }
    }

    private var pingAddress: String {
        "http://\(server.localIP):\(server.port)/v1/ping?t=\(server.token)"
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit())
        }
    }
}
