import Foundation
import ImageIO
import OSLog
import Vision

/// Serial recognition for the history index. Keep the OS workaround separate
/// from the search queue and from VisionKit's interactive text selection.
@MainActor final class HistoryOCR {
    enum Failure: Error, Codable, Sendable {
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

    enum Outcome: Codable, Sendable {
        case success([ImageTextIndex.Line])
        case failure(Failure)
    }

    // A failed reader can stay broken for the lifetime of its process. Once
    // observed, don't send the rest of this session's history to that reader.
    private var isolated = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
    private var worker: OCRWorker?
    private var idle: Task<Void, Never>?

    func stop() {
        idle?.cancel()
        idle = nil
        worker?.stop()
        worker = nil
    }

    func recognize(_ data: Data) async -> Outcome {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let result = isolated ? await isolatedRequest(data) : await Self.localRequest(data)
        guard !Task.isCancelled else { return .failure(.cancelled) }
        switch result {
        case .failure(.vision(Self.readerDomain, 1)), .failure(.worker):
            break
        case .failure(.timeout) where !isolated:
            break
        default:
            return result
        }
        // One recovery attempt at most. Never retry bad input or a cancelled
        // request. A stuck worker already had its full deadline.
        isolated = true
        Logger(subsystem: "studio.deernova.quick-snap", category: "ocr")
            .notice("Retrying image recognition in a fresh worker")
        return await isolatedRequest(data)
    }

    nonisolated private static func localRequest(_ data: Data) async -> Outcome {
        let request = VNRecognizeTextRequest()
        let result = await bounded { readLines(data, using: request) }
        switch result {
        case .failure(.cancelled), .failure(.timeout): request.cancel()
        default: break
        }
        return result
    }

    private func isolatedRequest(_ data: Data) async -> Outcome {
        idle?.cancel()
        idle = nil
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if worker?.isRunning != true {
            worker = try? await OCRWorker.start()
        }
        guard let worker else { return .failure(.worker) }
        let result = await Self.bounded { worker.exchange(data) }
        guard !Task.isCancelled else { stop(); return .failure(.cancelled) }
        switch result {
        case .success, .failure(.decode):
            // Reuse the loaded model across a batch, then release it when idle.
            idle = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                if !Task.isCancelled { self?.stop() }
            }
        case .failure:
            stop()
        }
        return result
    }

    // Neither synchronous Vision calls nor blocking pipe I/O belong on the
    // cooperative executor. Don't wait for a hung call after cancellation or
    // timeout. Only the first result is accepted, including a timeout.
    nonisolated private static func bounded(_ operation: @escaping () -> Outcome) async -> Outcome {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let (stream, output) = AsyncStream<Outcome>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            output.yield(.failure(.timeout))
        }
        let job = DispatchWorkItem { output.yield(autoreleasepool(invoking: operation)) }
        let qos: DispatchQoS.QoSClass = Task.currentPriority >= .userInitiated ? .userInitiated : .utility
        DispatchQueue.global(qos: qos).async(execute: job)
        defer {
            deadline.cancel()
            output.finish()
            job.cancel()
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? .failure(.cancelled)
    }

    nonisolated private static let readerDomain = "TextRecognition.CRImageReaderError"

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

        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        // Avoid dictionary corrections to identifiers such as "WRF-Hydro".
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            let reason = error as NSError
            // Vision can wrap the reader error in a framework-level error.
            if let cause = reason.userInfo[NSUnderlyingErrorKey] as? NSError,
               cause.domain == readerDomain, cause.code == 1 {
                return .failure(.vision(cause.domain, cause.code))
            }
            return .failure(.vision(reason.domain, reason.code))
        }
        let lines = (request.results ?? []).compactMap { observation -> ImageTextIndex.Line? in
            guard let best = observation.topCandidates(1).first else { return nil }
            return ImageTextIndex.Line(text: best.string, box: observation.boundingBox)
        }
        return .success(lines)
    }

    nonisolated fileprivate static let workerArgument = "--recognize-history-images"

    /// Run before NSApplication or clipboard monitoring starts. Preserve the
    /// single-image entry point for callers that pipe one file through stdin.
    nonisolated static func runWorkerIfRequested() {
        let arguments = CommandLine.arguments.dropFirst()
        let batch = arguments.elementsEqual([workerArgument])
        guard batch || arguments.elementsEqual(["--recognize-history-image"]) else { return }
        if !batch {
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { _exit(124) }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            repeat {
                try autoreleasepool {
                    let data = try batch ? OCRFrame.read(from: .standardInput) : FileHandle.standardInput.readToEnd()
                    guard let data else { throw Failure.decode }
                    let request = VNRecognizeTextRequest()
                    // Revision 3 can spend tens of seconds compiling on macOS 27.
                    // Revision 2 supports Simplified Chinese and English in accurate mode.
                    request.revision = VNRecognizeTextRequestRevision2
                    let response = try encoder.encode(readLines(data, using: request))
                    if batch { try OCRFrame.write(response, to: .standardOutput) }
                    else { try FileHandle.standardOutput.write(contentsOf: response) }
                }
            } while batch
            exit(EXIT_SUCCESS)
        } catch {
            exit(EXIT_FAILURE)
        }
    }
}

/// Only one exchange is in flight. Stopping the process also unblocks any
/// pending read or write, without closing a file descriptor under another thread.
private final class OCRWorker {
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    var isRunning: Bool { child.isRunning }

    static func start() async throws -> OCRWorker {
        let worker = OCRWorker()
        guard let executable = Bundle.main.executableURL,
              fcntl(worker.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0
        else { throw HistoryOCR.Failure.worker }
        worker.child.executableURL = executable
        worker.child.arguments = [HistoryOCR.workerArgument]
        worker.child.standardInput = worker.input
        worker.child.standardOutput = worker.output
        try worker.child.run()
        return worker
    }

    func exchange(_ data: Data) -> HistoryOCR.Outcome {
        do {
            try OCRFrame.write(data, to: input.fileHandleForWriting)
            let response = try OCRFrame.read(from: output.fileHandleForReading)
            return try PropertyListDecoder().decode(HistoryOCR.Outcome.self, from: response)
        } catch {
            return .failure(.worker)
        }
    }

    func stop() {
        if child.isRunning { child.terminate() }
    }
}

/// Length-prefixed frames keep binary image data and responses in memory.
/// A pipe may split even the four-byte header across several reads.
private enum OCRFrame {
    private static let limit = 64 * 1024 * 1024

    static func write(_ data: Data, to handle: FileHandle) throws {
        guard !data.isEmpty, data.count <= limit else { throw HistoryOCR.Failure.worker }
        var size = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: &size) { try handle.write(contentsOf: $0) }
        try handle.write(contentsOf: data)
    }

    static func read(from handle: FileHandle) throws -> Data {
        let header = try readExactly(4, from: handle)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count <= limit else { throw HistoryOCR.Failure.worker }
        return try readExactly(count, from: handle)
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            guard let bytes = try handle.read(upToCount: min(count - data.count, 65536)),
                  !bytes.isEmpty else { throw HistoryOCR.Failure.worker }
            data.append(bytes)
        }
        return data
    }
}
