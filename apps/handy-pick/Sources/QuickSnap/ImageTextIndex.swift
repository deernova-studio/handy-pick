import CoreGraphics
import Foundation
import QuickSnapCore
import VisionKit

/// On-device text index for history images. Results live in memory only and are
/// rebuilt from the history's original image data after a restart.
@MainActor final class ImageTextIndex {
    /// One recognized line. `box` is Vision's normalized rect with a bottom-left origin.
    struct Line: Codable, Sendable {
        let text: String
        let box: CGRect
        private let searchable: String

        init(text: String, box: CGRect) {
            self.text = text
            self.box = box
            // OCR sometimes inserts spaces between Chinese characters and around punctuation.
            searchable = text.filter { !$0.isWhitespace }
        }

        func matches(_ word: String) -> Bool {
            searchable.range(of: word, options: [.caseInsensitive, .widthInsensitive]) != nil
        }
    }

    /// The completed image ID, or nil for changes to the queue or index as a whole.
    var onChange: ((UUID?) -> Void)?
    /// Short user-facing message. Never contains clipboard content.
    var onError: ((String) -> Void)?

    /// Images still waiting, including the one being recognized.
    var remaining: Int { queue.count + (isRunningCurrent ? 1 : 0) }
    var failedCount: Int { failed.count }

    private let ocr = HistoryOCR()

    private var enabled = false
    /// Bumped when the index is switched off, so late results are discarded.
    private var generation = 0
    private var results: [UUID: [Line]] = [:]
    // VisionKit's selectable overlay needs its own analysis. Keep only recently
    // viewed originals, never every history image or an annotated revision.
    private var recent: [(id: UUID, analysis: ImageAnalysis)] = []
    private var preferred: UUID?
    private var failed: Set<UUID> = []
    /// Image data of the current history, shared with the history (no copies).
    private var live: [UUID: Data] = [:]
    /// Image IDs in history order, newest first.
    private var order: [UUID] = []
    private var queue: [UUID] = []
    private var running: (id: UUID, generation: Int)?
    private var task: Task<Void, Never>?

    private var isRunningCurrent: Bool {
        guard let running else { return false }
        return running.generation == generation && live[running.id] != nil
    }

    private var snapshot: (Int, Int, Int) { (results.count, failed.count, remaining) }

    func lines(for id: UUID) -> [Line] { results[id] ?? [] }

    func recognitionFailed(for id: UUID) -> Bool { failed.contains(id) }

    func recognitionPending(for id: UUID) -> Bool {
        live[id] != nil && results[id] == nil && !failed.contains(id)
    }

    func cachedAnalysis(for id: UUID) -> ImageAnalysis? {
        guard let position = recent.firstIndex(where: { $0.id == id }) else { return nil }
        let item = recent.remove(at: position)
        recent.insert(item, at: 0)
        return item.analysis
    }

    func remember(_ analysis: ImageAnalysis, for id: UUID) {
        guard enabled, live[id] != nil else { return }
        recent.removeAll { $0.id == id }
        recent.insert((id, analysis), at: 0)
        if recent.count > 4 { recent.removeLast() }
    }

    func prioritize(_ id: UUID) {
        guard queue.contains(id) else { return }
        preferred = id
        rebuildQueue()
    }

    func matchingLines(for id: UUID, words: [String]) -> [Line] {
        guard !words.isEmpty else { return [] }
        return lines(for: id).filter { line in words.contains(where: line.matches) }
    }

    /// Idempotent. Call when the setting or the history changes.
    func update(_ entries: [ClipboardHistory.Entry], enabled: Bool) {
        guard enabled else { disable(); return }
        let before = snapshot
        self.enabled = true
        live.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        for entry in entries {
            guard case .image(let data, _) = entry.content else { continue }
            live[entry.id] = data
            order.append(entry.id)
        }
        // Deleted records lose their index; finished ones are never recognized again.
        results = results.filter { live[$0.key] != nil }
        recent.removeAll { live[$0.id] == nil }
        if let preferred, live[preferred] == nil { self.preferred = nil }
        failed = failed.filter { live[$0] != nil }
        if let running, live[running.id] == nil { task?.cancel() }
        if live.isEmpty { ocr.stop() }
        rebuildQueue()
        startNext()
        if snapshot != before { onChange?(nil) }
    }

    /// Re-queues only the images whose recognition failed.
    func retryFailures() {
        guard enabled, !failed.isEmpty else { return }
        failed.removeAll()
        rebuildQueue()
        startNext()
        onChange?(nil)
    }

    private func disable() {
        guard enabled else { return }
        enabled = false
        generation += 1
        task?.cancel()
        ocr.stop()
        task = nil
        results.removeAll()
        recent.removeAll()
        preferred = nil
        failed.removeAll()
        live.removeAll()
        order.removeAll()
        queue.removeAll()
        onChange?(nil)
    }

    /// History order puts the newest image first, so new copies never wait behind a backlog.
    private func rebuildQueue() {
        let active = isRunningCurrent ? running?.id : nil
        queue = order.filter { results[$0] == nil && !failed.contains($0) && $0 != active }
        if let preferred, let position = queue.firstIndex(of: preferred) {
            queue.remove(at: position)
            queue.insert(preferred, at: 0)
        }
    }

    /// Keep one active request until its result, timeout or cancellation.
    private func startNext() {
        while enabled, running == nil, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let data = live[id] else { continue }
            let current = generation
            running = (id, current)
            let priority: TaskPriority = (id == preferred || id == order.first) ? .userInitiated : .utility
            if id == preferred { preferred = nil }
            task = Task(priority: priority) { [weak self, ocr] in
                let outcome = await ocr.recognize(data)
                self?.finish(id, generation: current, outcome: outcome)
            }
        }
    }

    private func finish(_ id: UUID, generation finished: Int, outcome: HistoryOCR.Outcome) {
        running = nil
        if finished == generation {
            task = nil
            // Skip results for records deleted while they were being recognized.
            if live[id] != nil {
                switch outcome {
                case .success(let lines):
                    results[id] = lines
                case .failure(let failure):
                    failed.insert(id)
                    onError?(failure.message)
                }
                onChange?(id)
            }
        }
        startNext()
    }
}
