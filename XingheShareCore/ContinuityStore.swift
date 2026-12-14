import Foundation

enum ContinuitySettingsKey {
    static let relayBaseURL = "relayBaseURL"
    static let relayToken = "relayToken"
    static let directBaseURL = "directBaseURL"
    static let directToken = "directToken"
    static let deviceId = "deviceId"
    static let targetDeviceId = "continuityTargetDeviceId"
}

/// App Group bridge between the host app and the share extension.
///
/// The sideload profile uses the Poki team group. The project-owned group is
/// kept as a fallback for teams that can provision it. The runtime picks the
/// first group actually present in the process entitlements; when neither is
/// available the code falls back to the current process container.
enum ContinuityShared {
    static let appGroupCandidates = [
        "group.nz.zheha.poki.33M6VVVWZ5",
        "group.com.example.xinghebridge"
    ]

    private static let resolvedAppGroupID: String? = appGroupCandidates.first {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: $0
        ) != nil
    }

    static var appGroupContainerURL: URL? {
        guard let groupID = resolvedAppGroupID else { return nil }
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupID
        )
    }

    static var hasAppGroup: Bool {
        appGroupContainerURL != nil
    }

    static var sharedDefaults: UserDefaults? {
        guard let groupID = resolvedAppGroupID else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    static var settingsDefaults: UserDefaults {
        sharedDefaults ?? .standard
    }

    static func storageDirectory() -> URL? {
        let base: URL?
        if let container = appGroupContainerURL {
            base = container
        } else {
            base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first
        }
        guard let base else { return nil }
        let directory = base.appendingPathComponent("Continuity", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }
}

struct ContinuityInboxEntry: Codable, Equatable, Sendable {
    let cursor: UInt64
    var envelope: ContinuityEnvelope
    var relayedAt: Int64?
    var queuedAt: Int64
}

struct ContinuityPersistedState: Codable {
    var epoch: UInt32 = UInt32.random(in: 1...UInt32.max)
    var nextCursor: UInt64 = 1
    var queue: [ContinuityEnvelope] = []
    var inbox: [ContinuityInboxEntry] = []

    enum CodingKeys: String, CodingKey {
        case epoch
        case nextCursor
        case queue
        case inbox
    }

    init() {}

    /// Reads the item-aware state and migrates the URL-only build-52 shape.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        epoch = (try? container.decode(UInt32.self, forKey: .epoch))
            ?? UInt32.random(in: 1...UInt32.max)
        nextCursor = (try? container.decode(
            UInt64.self,
            forKey: .nextCursor
        )) ?? 1

        if let envelopes = try? container.decode(
            [ContinuityEnvelope].self,
            forKey: .queue
        ) {
            queue = envelopes
        } else if let records = try? container.decode(
            [ContinuityRecord].self,
            forKey: .queue
        ) {
            queue = records.map { Self.legacyEnvelope($0) }
        } else {
            queue = []
        }

        if let entries = try? container.decode(
            [ContinuityInboxEntry].self,
            forKey: .inbox
        ) {
            inbox = entries
        } else if let legacy = try? container.decode(
            [LegacyInboxEntry].self,
            forKey: .inbox
        ) {
            inbox = legacy.map {
                ContinuityInboxEntry(
                    cursor: $0.cursor,
                    envelope: Self.legacyEnvelope($0.record),
                    relayedAt: $0.relayedAt,
                    queuedAt: $0.queuedAt
                )
            }
        } else {
            inbox = []
        }
    }

    private struct LegacyInboxEntry: Codable {
        let cursor: UInt64
        let record: ContinuityRecord
        var relayedAt: Int64?
        var queuedAt: Int64
    }

    private static func legacyEnvelope(
        _ record: ContinuityRecord
    ) -> ContinuityEnvelope {
        let kind: SharedItemKind
        switch record.appId {
        case "text":
            kind = .text
        case "file":
            kind = .file
        default:
            kind = .url
        }
        let value = kind == .url ? record.canonicalUrl : record.title
        return ContinuityEnvelope(
            record: record,
            item: SharedItem(
                id: record.id,
                kind: kind,
                value: value,
                title: record.title,
                sourceApp: kind == .url
                    ? (record.appId == "bilibili" ? "bilibili" : "browser")
                    : nil,
                createdAt: record.createdAt
            )
        )
    }
}

struct ContinuityInboxSnapshot {
    let epoch: UInt32
    let entries: [ContinuityInboxEntry]
    let nextCursor: UInt64
}

enum ContinuityAckResult: Equatable {
    case acked(alreadyAcked: Bool, nextCursor: UInt64)
    case epochMismatch(currentEpoch: UInt32)
}

/// Persistent queue + LAN inbox, stored in the App Group container when it is
/// available. Every record is stored before any network call, so a killed
/// extension never loses a share.
final class ContinuityStore {
    static let shared = ContinuityStore()

    private static let inboxCapacity = 64
    private let lock = NSLock()
    private let fileURL: URL?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        fileURL = ContinuityShared.storageDirectory()?
            .appendingPathComponent("state.json")
    }

    var usesAppGroup: Bool {
        ContinuityShared.hasAppGroup
    }

    var pendingCount: Int {
        withState { $0.queue.count }
    }

    func pendingEnvelopes() -> [ContinuityEnvelope] {
        return withState { state in
            state.queue.sorted {
                $0.record.createdAt < $1.record.createdAt
            }
        }
    }

    @discardableResult
    func add(_ envelope: ContinuityEnvelope) -> Bool {
        guard envelope.record.id == envelope.item.id else {
            return false
        }
        var cleanupIDs: [String] = []
        let added = withState { state in
            let now = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            let queuedIDs = Set(state.queue.map { $0.record.id })
            for entry in state.inbox
            where entry.envelope.record.expiresAt <= now {
                let id = entry.envelope.record.id
                if !queuedIDs.contains(id) {
                    cleanupIDs.append(id)
                }
            }
            state.inbox.removeAll { entry in
                entry.envelope.record.expiresAt <= now
                    && !queuedIDs.contains(entry.envelope.record.id)
            }
            if let queueIndex = state.queue.firstIndex(
                where: { $0.record.id == envelope.record.id }
            ) {
                state.queue[queueIndex] = envelope
            } else {
                state.queue.append(envelope)
            }
            if let index = state.inbox.firstIndex(
                where: { $0.envelope.record.id == envelope.record.id }
            ) {
                state.inbox[index].envelope = envelope
            } else {
                let entry = ContinuityInboxEntry(
                    cursor: state.nextCursor,
                    envelope: envelope,
                    relayedAt: nil,
                    queuedAt: envelope.record.createdAt
                )
                state.nextCursor += 1
                state.inbox.append(entry)
                if state.inbox.count > Self.inboxCapacity {
                    let overflow = state.inbox.count - Self.inboxCapacity
                    for removed in state.inbox.prefix(overflow) {
                        let id = removed.envelope.record.id
                        if !queuedIDs.contains(id) {
                            cleanupIDs.append(id)
                        }
                    }
                    state.inbox.removeFirst(overflow)
                }
            }
            return true
        }
        for id in cleanupIDs {
            ContinuityFileStore.remove(id: id)
        }
        return added
    }

    func markRelayed(id: String, eventId: String?) {
        _ = eventId
        withState { state in
            state.queue.removeAll { $0.record.id == id }
            if let index = state.inbox.firstIndex(
                where: { $0.envelope.record.id == id }
            ) {
                state.inbox[index].relayedAt = Int64(
                    (Date().timeIntervalSince1970 * 1000).rounded()
                )
            }
        }
    }

    func removeQueued(id: String) {
        withState { state in
            state.queue.removeAll { $0.record.id == id }
        }
    }

    /// Acknowledges a direct-LAN record after Huawei opened it. The epoch must
    /// match the current store epoch; a repeated/unknown eventId is idempotent.
    /// The record is removed from both the retry queue and the LAN inbox.
    func ack(eventId: String, epoch: UInt32) -> ContinuityAckResult {
        let result = withState { state -> ContinuityAckResult in
            guard state.epoch == epoch else {
                return .epochMismatch(currentEpoch: state.epoch)
            }
            let inboxCount = state.inbox.count
            let queueCount = state.queue.count
            state.inbox.removeAll { $0.envelope.record.id == eventId }
            state.queue.removeAll { $0.record.id == eventId }
            let changed = state.inbox.count != inboxCount
                || state.queue.count != queueCount
            return .acked(
                alreadyAcked: !changed,
                nextCursor: state.nextCursor > 0 ? state.nextCursor - 1 : 0
            )
        }
        if case .acked(_, _) = result {
            ContinuityFileStore.remove(id: eventId)
        }
        return result
    }

    func envelope(for id: String) -> ContinuityEnvelope? {
        withState { state in
            if let entry = state.inbox.first(
                where: { $0.envelope.record.id == id }
            ) {
                return entry.envelope
            }
            return state.queue.first(
                where: { $0.record.id == id }
            )
        }
    }

    func item(for id: String) -> SharedItem? {
        envelope(for: id)?.item
    }

    func inbox(after: UInt64, limit: Int) -> ContinuityInboxSnapshot {
        withState { state in
            let safeLimit = max(1, min(limit, Self.inboxCapacity))
            let entries = Array(state.inbox
                .filter { $0.cursor > after }
                .prefix(safeLimit))
            return ContinuityInboxSnapshot(
                epoch: state.epoch,
                entries: entries,
                // Advance only past the page actually returned. Using the
                // global newest cursor skips every event after the first page.
                nextCursor: entries.last?.cursor ?? after
            )
        }
    }

    static func jsonObject(for record: ContinuityRecord) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(record),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    static func jsonObject(for item: SharedItem) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(item),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    private func withState<T>(_ body: (inout ContinuityPersistedState) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        var state = loadState()
        let result = body(&state)
        saveState(state)
        return result
    }

    private func loadState() -> ContinuityPersistedState {
        guard let fileURL = fileURL,
              let data = try? Data(contentsOf: fileURL),
              let state = try? decoder.decode(ContinuityPersistedState.self, from: data) else {
            return ContinuityPersistedState()
        }
        return state
    }

    private func saveState(_ state: ContinuityPersistedState) {
        guard let fileURL = fileURL,
              let data = try? encoder.encode(state) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }
}
