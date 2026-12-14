import Foundation

enum SharedItemKind: String, Codable, Sendable, Equatable {
    case url
    case text
    case file
}

/// Raw item captured by the share extension. Binary file content never enters
/// this JSON model; small files are stored in the App Group and fetched by id.
struct SharedItem: Codable, Equatable, Sendable {
    let id: String
    let kind: SharedItemKind
    let value: String
    let title: String?
    let mime: String?
    let size: Int?
    let sourceApp: String?
    let createdAt: Int64?

    init(
        id: String,
        kind: SharedItemKind,
        value: String,
        title: String? = nil,
        mime: String? = nil,
        size: Int? = nil,
        sourceApp: String? = nil,
        createdAt: Int64? = nil
    ) {
        self.id = id
        self.kind = kind
        self.value = value
        self.title = title
        self.mime = mime
        self.size = size
        self.sourceApp = sourceApp
        self.createdAt = createdAt
    }
}

/// Relay body / queue entry: `{ "record": ..., "item": ... }`.
struct ContinuityEnvelope: Codable, Equatable, Sendable {
    let record: ContinuityRecord
    let item: SharedItem
}

enum SharedItemFactory {
    static func url(
        id: String,
        canonicalUrl: String,
        title: String?,
        sourceApp: String?,
        createdAt: Int64
    ) -> SharedItem {
        SharedItem(
            id: id,
            kind: .url,
            value: canonicalUrl,
            title: ContinuityText.cleanTitle(title),
            sourceApp: sourceApp,
            createdAt: createdAt
        )
    }

    static func text(
        id: String,
        text: String,
        title: String?,
        createdAt: Int64
    ) -> SharedItem {
        SharedItem(
            id: id,
            kind: .text,
            value: text,
            title: ContinuityText.cleanTitle(title),
            createdAt: createdAt
        )
    }

    static func file(
        id: String,
        filename: String,
        title: String?,
        mime: String?,
        size: Int?,
        createdAt: Int64
    ) -> SharedItem {
        SharedItem(
            id: id,
            kind: .file,
            value: filename,
            title: ContinuityText.cleanTitle(title) ?? filename,
            mime: mime,
            size: size,
            createdAt: createdAt
        )
    }
}
