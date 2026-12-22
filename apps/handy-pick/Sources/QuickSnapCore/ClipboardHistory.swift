import Foundation

/// In-memory model. Only an explicit opt-in by the app enables persistence.
public struct ClipboardHistory {
    public enum Content: Equatable, Codable {
        case text(String)
        case image(Data, type: String)

        public var byteCount: Int {
            switch self {
            case .text(let text): return text.utf8.count
            case .image(let data, _): return data.count
            }
        }
    }

    public struct Entry: Identifiable, Equatable, Codable {
        public let id: UUID
        public let content: Content
        public fileprivate(set) var isFavorite: Bool
        public fileprivate(set) var pinnedAt: Date?
        public fileprivate(set) var source: String?
        public let firstCopiedAt: Date
        public fileprivate(set) var lastCopiedAt: Date
        public fileprivate(set) var copyCount: Int

        public var isProtected: Bool { isFavorite || pinnedAt != nil }

        private enum CodingKeys: String, CodingKey {
            case id, content, pinnedAt, source, firstCopiedAt, lastCopiedAt, copyCount
            case isFavorite = "pinned"
        }
    }

    public private(set) var entries: [Entry] = []
    public private(set) var byteCount = 0
    public let maximumBytes: Int
    public private(set) var maximumCount: Int
    public private(set) var retentionDays: Int = 0

    public init(maximumCount: Int = 60, maximumBytes: Int = 64 * 1024 * 1024) {
        self.maximumCount = max(0, maximumCount)
        self.maximumBytes = max(0, maximumBytes)
    }

    @discardableResult public mutating func insert(_ content: Content, source: String? = nil) -> Bool {
        let size = content.byteCount
        guard size > 0, size <= maximumBytes, maximumCount > 0 else { return false }
        let now = Date()
        if let index = entries.firstIndex(where: { $0.content == content }) {
            var entry = entries.remove(at: index)
            entry.copyCount += 1
            entry.lastCopiedAt = now
            if let source { entry.source = source }
            entries.insert(entry, at: 0)
        } else {
            // Favorites and pins must never be silently evicted to make room.
            let reserved = entries.lazy.filter(\.isProtected).reduce(0) { $0 + $1.content.byteCount }
            guard size <= maximumBytes - reserved else { return false }
            entries.insert(Entry(id: UUID(), content: content, isFavorite: false, source: source,
                                 firstCopiedAt: now, lastCopiedAt: now, copyCount: 1), at: 0)
            byteCount += size
        }
        prune()
        return true
    }

    public mutating func toggleFavorite(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].isFavorite.toggle()
        prune()
    }

    public mutating func togglePin(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].pinnedAt = entries[index].pinnedAt == nil ? Date() : nil
        prune()
    }

    public mutating func setLimits(count: Int, days: Int) {
        maximumCount = max(0, count)
        retentionDays = max(0, days)
        prune()
    }

    @discardableResult public mutating func prune() -> Int {
        let before = entries.count
        let cutoff = retentionDays == 0 ? Date.distantPast : Date().addingTimeInterval(-Double(retentionDays) * 86400)
        var remaining = maximumCount
        entries.removeAll { entry in
            guard !entry.isProtected else { return false }
            if remaining == 0 || entry.lastCopiedAt < cutoff { return true }
            remaining -= 1
            return false
        }
        if before != entries.count { recount() }
        while byteCount > maximumBytes, let last = entries.lastIndex(where: { !$0.isProtected }) {
            byteCount -= entries.remove(at: last).content.byteCount
        }
        return before - entries.count
    }

    public mutating func restore(_ saved: [Entry]) throws {
        var seen = Set<UUID>()
        var bytes = 0
        for entry in saved {
            let size = entry.content.byteCount
            guard size > 0, size <= maximumBytes - bytes, entry.copyCount > 0,
                  entry.copyCount < Int.max, seen.insert(entry.id).inserted else {
                throw CocoaError(.fileReadCorruptFile)
            }
            bytes += size
        }
        entries = saved
        byteCount = bytes
    }

    public mutating func remove(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        byteCount -= entries.remove(at: index).content.byteCount
    }

    public mutating func clear(includingProtected: Bool = true) {
        entries.removeAll { includingProtected || !$0.isProtected }
        recount()
    }

    private mutating func recount() {
        byteCount = entries.reduce(0) { $0 + $1.content.byteCount }
    }
}
