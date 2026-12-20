import CoreGraphics
import Foundation
import ImageIO
import OSLog
import QuickSnapCore
import Vision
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

    private enum Failure: Error, Codable {
        case decode
        case vision(String, Int)
        case worker
        case timeout
        case cancelled

        var message: String {
            switch self {
            case .decode: return L10n.text("ocr.decode")
            case .worker: return L10n.text("ocr.worker")
            case .timeout: return L10n.text("ocr.timeout")
            case .vision(_, let code): return L10n.format("ocr.error", code)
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

    private func finish(_ id: UUID, generation finished: Int, outcome: Outcome) {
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

    private enum Outcome: Codable, Sendable {
        case success([Line])
        case failure(Failure)
    }

    nonisolated private static func recognize(_ data: Data) async -> Outcome {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 {
            // A failed CRImageReader can poison all later requests in that process.
            let first = await isolatedRequest(data)
            guard case .failure(.vision("TextRecognition.CRImageReaderError", 1)) = first,
                  !Task.isCancelled else { return first }
            Logger(subsystem: "studio.deernova.quick-snap", category: "ocr")
                .notice("CRImageReaderError 1: retrying once in a fresh process")
            return await isolatedRequest(data)
        }

        let request = VNRecognizeTextRequest()
        return await withTaskCancellationHandler {
            readLines(data, using: request)
        } onCancel: {
            request.cancel()
        }
    }

    // Decode one bounded thumbnail. A picture with no text is a valid result.
    nonisolated private static func readLines(_ data: Data, using request: VNRecognizeTextRequest) -> Outcome {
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

        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        // Avoid dictionary corrections to identifiers such as "WRF-Hydro".
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            let reason = error as NSError
            return .failure(Task.isCancelled ? .cancelled : .vision(reason.domain, reason.code))
        }
        let lines = (request.results ?? []).compactMap { observation -> Line? in
            guard let best = observation.topCandidates(1).first else { return nil }
            return Line(text: best.string, box: observation.boundingBox)
        }
        return .success(lines)
    }
}

// Run the same signed executable without constructing NSApplication or starting
// clipboard monitoring. Each worker sees one image, with pipes in both directions.
extension ImageTextIndex {
    nonisolated static let workerArgument = "--recognize-history-image"
    nonisolated private static let timedOut: Int32 = 124

    nonisolated static func runWorker() -> Never {
        // A stalled Vision call shouldn't block the serial queue indefinitely.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { _exit(timedOut) }
        do {
            guard let data = try FileHandle.standardInput.readToEnd() else { exit(EXIT_FAILURE) }
            let request = VNRecognizeTextRequest()
            // Revision 3 can spend tens of seconds compiling on macOS 27.
            // Revision 2 still supports Simplified Chinese and English in accurate mode.
            request.revision = VNRecognizeTextRequestRevision2
            let result = readLines(data, using: request)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try FileHandle.standardOutput.write(contentsOf: encoder.encode(result))
            exit(EXIT_SUCCESS)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    nonisolated private static func isolatedRequest(_ data: Data) async -> Outcome {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let executable = Bundle.main.executableURL else { return .failure(.worker) }
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        child.executableURL = executable
        child.arguments = [workerArgument]
        child.standardInput = input
        child.standardOutput = output
        let writer = input.fileHandleForWriting
        // A cancelled child can close its end while an image is being sent.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return .failure(.worker) }
        do {
            try child.run()
            return try await withTaskCancellationHandler {
                try writer.write(contentsOf: data)
                try writer.close()
                let response = try output.fileHandleForReading.readToEnd()
                child.waitUntilExit()
                guard !Task.isCancelled else { return .failure(.cancelled) }
                if child.terminationStatus == timedOut { return .failure(.timeout) }
                guard child.terminationStatus == 0, let response else { return .failure(.worker) }
                return try PropertyListDecoder().decode(Outcome.self, from: response)
            } onCancel: {
                if child.isRunning { child.terminate() }
            }
        } catch {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
            return .failure(Task.isCancelled ? .cancelled : .worker)
        }
    }
}
