import CoreGraphics
import Foundation
import ImageIO
import QuickSnapCore
import Vision
import VisionKit

/// On-device text index for history images. Results live in memory only and are
/// rebuilt from the history's original image data after a restart.
@MainActor final class ImageTextIndex {
    /// One recognized line. `box` is Vision's normalized rect with a bottom-left origin.
    struct Line: Sendable {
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

    /// Progress or completion, always on the main thread.
    var onChange: (() -> Void)?
    /// Short user-facing message. Never contains clipboard content.
    var onError: ((String) -> Void)?

    /// Images still waiting, including the one being recognized.
    var remaining: Int { queue.count + (isRunningCurrent ? 1 : 0) }
    var failedCount: Int { failed.count }

    private enum Failure: Error {
        case decode
        case vision(Int)
        case cancelled

        var message: String {
            switch self {
            case .decode: return L10n.text("ocr.decode")
            case .vision(let code): return L10n.format("ocr.error", code)
            case .cancelled: return L10n.text("ocr.cancelled")
            }
        }
    }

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
        rebuildQueue()
        startNext()
        if snapshot != before { onChange?() }
    }

    /// Re-queues only the images whose recognition failed.
    func retryFailures() {
        guard enabled, !failed.isEmpty else { return }
        failed.removeAll()
        rebuildQueue()
        startNext()
        onChange?()
    }

    private func disable() {
        guard enabled else { return }
        enabled = false
        generation += 1
        task?.cancel()
        task = nil
        results.removeAll()
        recent.removeAll()
        preferred = nil
        failed.removeAll()
        live.removeAll()
        order.removeAll()
        queue.removeAll()
        onChange?()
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

    /// Recognizes one image at a time. `running` stays set until that work returns,
    /// even if it became stale, so two images are never processed in parallel.
    private func startNext() {
        while enabled, running == nil, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let data = live[id] else { continue }
            let current = generation
            running = (id, current)
            let priority: TaskPriority = (id == preferred || id == order.first) ? .userInitiated : .utility
            if id == preferred { preferred = nil }
            task = Task.detached(priority: priority) { [weak self] in
                let outcome = await ImageTextIndex.recognize(data)
                await self?.finish(id, generation: current, outcome: outcome)
            }
        }
    }

    private func finish(_ id: UUID, generation finished: Int, outcome: Result<[Line], Failure>) {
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
                onChange?()
            }
        }
        startNext()
    }

    /// Runs off the main actor. Decodes a bounded thumbnail and releases it when done;
    /// an image without text is a normal result with no lines.
    nonisolated private static func recognize(_ data: Data) async -> Result<[Line], Failure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2500
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return .failure(.decode)
        }
        if Task.isCancelled { return .failure(.cancelled) }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        // Avoid dictionary corrections to identifiers such as "WRF-Hydro".
        request.usesLanguageCorrection = false
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            } onCancel: {
                request.cancel()
            }
        } catch {
            return .failure(Task.isCancelled ? .cancelled : .vision((error as NSError).code))
        }
        let lines = (request.results ?? []).compactMap { observation -> Line? in
            guard let best = observation.topCandidates(1).first else { return nil }
            return Line(text: best.string, box: observation.boundingBox)
        }
        return .success(lines)
    }
}
