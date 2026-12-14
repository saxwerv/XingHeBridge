import Foundation

/// Continuity v1 record shared by the iOS share extension and the host app.
/// Contract: docs/reference/CONTINUITY_PROTOCOL.md.
struct ContinuityRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let id: String
    let appId: String
    let contentId: String
    let canonicalUrl: String
    let title: String
    let positionMs: Int?
    let sourceDeviceId: String
    let targetDeviceId: String
    let createdAt: Int64
    let expiresAt: Int64
    let nonce: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case appId
        case contentId
        case canonicalUrl
        case title
        case positionMs
        case sourceDeviceId
        case targetDeviceId
        case createdAt
        case expiresAt
        case nonce
    }

    init(
        schemaVersion: Int = 1,
        id: String,
        appId: String,
        contentId: String,
        canonicalUrl: String,
        title: String,
        positionMs: Int? = nil,
        sourceDeviceId: String,
        targetDeviceId: String,
        createdAt: Int64,
        expiresAt: Int64,
        nonce: String
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.appId = appId
        self.contentId = contentId
        self.canonicalUrl = canonicalUrl
        self.title = title
        self.positionMs = positionMs
        self.sourceDeviceId = sourceDeviceId
        self.targetDeviceId = targetDeviceId
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.nonce = nonce
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(appId, forKey: .appId)
        try container.encode(contentId, forKey: .contentId)
        try container.encode(canonicalUrl, forKey: .canonicalUrl)
        try container.encode(title, forKey: .title)
        if let positionMs {
            try container.encode(positionMs, forKey: .positionMs)
        } else {
            // The protocol keeps the key present with an explicit null.
            try container.encodeNil(forKey: .positionMs)
        }
        try container.encode(sourceDeviceId, forKey: .sourceDeviceId)
        try container.encode(targetDeviceId, forKey: .targetDeviceId)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(expiresAt, forKey: .expiresAt)
        try container.encode(nonce, forKey: .nonce)
    }
}

enum ContinuityRecordFactory {
    /// Continuity records expire after ten minutes; relay treats `id` as an
    /// idempotency key and the queue removes duplicates by the same id.
    static let ttlMilliseconds: Int64 = 10 * 60 * 1000

    static func make(
        link: ContinuityLink,
        title: String?,
        sourceDeviceId: String,
        targetDeviceId: String,
        id: String = UUID().uuidString,
        createdAt: Int64? = nil,
        now: Date = Date()
    ) -> ContinuityRecord {
        make(
            id: id,
            appId: link.app.rawValue,
            contentId: link.contentId,
            canonicalUrl: link.canonicalUrl,
            title: ContinuityText.cleanTitle(title) ?? fallbackTitle(for: link),
            positionMs: link.positionMs,
            sourceDeviceId: sourceDeviceId,
            targetDeviceId: targetDeviceId,
            createdAt: createdAt ?? milliseconds(now)
        )
    }

    static func make(
        item: SharedItem,
        title: String?,
        sourceDeviceId: String,
        targetDeviceId: String,
        now: Date = Date()
    ) -> ContinuityRecord {
        let created = item.createdAt ?? milliseconds(now)
        switch item.kind {
        case .url:
            if let link = ContinuityLinkParser.parse(item.value) {
                return make(
                    link: link,
                    title: title ?? item.title,
                    sourceDeviceId: sourceDeviceId,
                    targetDeviceId: targetDeviceId,
                    id: item.id,
                    createdAt: created,
                    now: now
                )
            }
            return make(
                id: item.id,
                appId: "web",
                contentId: "",
                canonicalUrl: item.value,
                title: ContinuityText.cleanTitle(title)
                    ?? item.title
                    ?? "链接",
                sourceDeviceId: sourceDeviceId,
                targetDeviceId: targetDeviceId,
                createdAt: created
            )
        case .text:
            // Text/file records intentionally have no public URL. The relay
            // must accept empty contentId/canonicalUrl for these appIds.
            return make(
                id: item.id,
                appId: "text",
                contentId: "",
                canonicalUrl: "",
                title: ContinuityText.cleanTitle(title)
                    ?? item.title
                    ?? ContinuityText.summary(item.value)
                    ?? "文本",
                sourceDeviceId: sourceDeviceId,
                targetDeviceId: targetDeviceId,
                createdAt: created
            )
        case .file:
            return make(
                id: item.id,
                appId: "file",
                contentId: "",
                canonicalUrl: "",
                title: ContinuityText.cleanTitle(title)
                    ?? item.title
                    ?? (item.value.isEmpty ? "文件" : item.value),
                sourceDeviceId: sourceDeviceId,
                targetDeviceId: targetDeviceId,
                createdAt: created
            )
        }
    }

    static func milliseconds(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func make(
        id: String,
        appId: String,
        contentId: String,
        canonicalUrl: String,
        title: String,
        positionMs: Int? = nil,
        sourceDeviceId: String,
        targetDeviceId: String,
        createdAt: Int64
    ) -> ContinuityRecord {
        let trimmedSource = sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTarget = targetDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContinuityRecord(
            id: id,
            appId: appId,
            contentId: contentId,
            canonicalUrl: canonicalUrl,
            title: title,
            positionMs: positionMs,
            sourceDeviceId: trimmedSource.isEmpty ? "iphone-demo" : trimmedSource,
            targetDeviceId: trimmedTarget.isEmpty ? "huawei-demo" : trimmedTarget,
            createdAt: createdAt,
            expiresAt: createdAt + ttlMilliseconds,
            nonce: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        )
    }

    private static func fallbackTitle(for link: ContinuityLink) -> String {
        switch link.app {
        case .bilibili:
            return "Bilibili 视频 \(link.contentId)"
        case .web:
            if let host = URL(string: link.canonicalUrl)?.host, !host.isEmpty {
                return host
            }
            return "网页"
        }
    }
}
