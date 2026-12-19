import Foundation

/// In-memory clipboard history. Pinned entries still count toward the byte limit.
public struct ClipboardHistory {
    public enum Content: Equatable {
        case text(String)
        case image(Data, type: String)

        public var byteCount: Int {
            switch self {
            case .text(let text): return text.utf8.count
            case .image(let data, _): return data.count
            }
        }
    }

    public struct Entry: Identifiable, Equatable {
        public let id: UUID
        public let content: Content
        public fileprivate(set) var pinned: Bool
        public fileprivate(set) var source: String?
        public let firstCopiedAt: Date
        public fileprivate(set) var lastCopiedAt: Date
        public fileprivate(set) var copyCount: Int
    }

    public private(set) var entries: [Entry] = []
    public private(set) var byteCount = 0
    public let maximumBytes: Int
    public let maximumCount: Int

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
            // Full pins must never silently evict another pin to make room.
            let reserved = entries.lazy.filter(\.pinned).reduce(0) { $0 + $1.content.byteCount }
            guard size <= maximumBytes - reserved else { return false }
            entries.insert(Entry(id: UUID(), content: content, pinned: false, source: source,
                                 firstCopiedAt: now, lastCopiedAt: now, copyCount: 1), at: 0)
            byteCount += size
        }
        prune()
        return true
    }

    public mutating func togglePin(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].pinned.toggle()
        prune()
    }

    private mutating func prune() {
        let before = entries.count
        var remaining = maximumCount
        entries.removeAll { entry in
            guard !entry.pinned else { return false }
            if remaining == 0 { return true }
            remaining -= 1
            return false
        }
        if before != entries.count { recount() }
        while byteCount > maximumBytes, let last = entries.lastIndex(where: { !$0.pinned }) {
            byteCount -= entries.remove(at: last).content.byteCount
        }
    }

    public mutating func remove(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        byteCount -= entries.remove(at: index).content.byteCount
    }

    public mutating func clear(includingPinned: Bool = true) {
        entries.removeAll { includingPinned || !$0.pinned }
        recount()
    }

    private mutating func recount() {
        byteCount = entries.reduce(0) { $0 + $1.content.byteCount }
    }
}
