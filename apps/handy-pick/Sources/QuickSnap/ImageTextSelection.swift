import AppKit
import VisionKit
import OSLog

/// On-device Live Text over the exact crop displayed to the user.
@MainActor final class ImageTextSelection: NSImageView, ImageAnalysisOverlayViewDelegate {
    let overlay = ImageAnalysisOverlayView(frame: .zero)
    private let status = NSTextField(labelWithString: "")
    private var statusKey = "ocr.reading" {
        didSet { status.stringValue = L10n.text(statusKey); needsLayout = true }
    }
    private static let analyzer = ImageAnalyzer()
    private let progress = NSProgressIndicator()
    private let statusSurface = PaperlightSurface()
    private let retry = NSButton(title: "", target: nil, action: nil)
    private var loadingTask: Task<Void, Never>?
    private var loadingShownAt: TimeInterval?
    private var sourceImage: CGImage?
    var onAnalysis: ((ImageAnalysis) -> Void)?
    private var work: Task<Void, Never>?
    private let feedback = ShortcutFeedback()
    private(set) var recognitionFinished = false
    private(set) var recognizedText = ""
    var onConfirm: (() -> Void)?
    var onUndo: (() -> Void)?
    private let quiet: Bool
    var onCancel: (() -> Void)?
    var searchHighlights: [CGRect] = [] { didSet { needsDisplay = true } }

    // Vision rectangles use a bottom-left origin. Draw over the preview only,
    // keeping matches out of the original, annotated copies and desktop pins.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !searchHighlights.isEmpty else { return }
        NSColor.systemYellow.withAlphaComponent(0.3).setFill()
        for box in searchHighlights {
            let y = isFlipped ? 1 - box.maxY : box.minY
            let rect = NSRect(x: box.minX * bounds.width, y: y * bounds.height,
                              width: box.width * bounds.width, height: box.height * bounds.height)
            NSBezierPath(roundedRect: rect.insetBy(dx: -2, dy: -1), xRadius: 3, yRadius: 3).fill()
        }
    }

    init(image: CGImage, frame: NSRect, quiet: Bool = false, cached: ImageAnalysis? = nil) {
        self.quiet = quiet
        super.init(frame: frame)
        self.image = NSImage(cgImage: image, size: frame.size)
        imageScaling = .scaleAxesIndependently
        overlay.frame = bounds; overlay.autoresizingMask = [.width, .height]
        overlay.delegate = self; overlay.trackingImageView = self
        overlay.preferredInteractionTypes = .textSelection
        overlay.isSupplementaryInterfaceHidden = true
        addSubview(overlay)
        sourceImage = image
        status.font = Paperlight.caption; status.textColor = Paperlight.secondary
        refreshLanguage()
        statusSurface.fill = Paperlight.raised; statusSurface.radius = 8
        statusSurface.isHidden = true; addSubview(statusSurface)
        progress.style = .spinning; progress.controlSize = .small
        statusSurface.addSubview(progress); statusSurface.addSubview(status)
        retry.bezelStyle = .rounded; retry.controlSize = .small
        retry.target = self; retry.action = #selector(retryRecognition)
        retry.isHidden = true; statusSurface.addSubview(retry)
        if let cached { apply(cached) } else { recognize() }
    }

    func refreshLanguage() {
        status.setAccessibilityLabel(L10n.text("ocr.status"))
        status.stringValue = L10n.text(statusKey)
        retry.title = L10n.text("ocr.retry")
        needsLayout = true
    }

    private func apply(_ analysis: ImageAnalysis) {
        recognitionFinished = true; recognizedText = analysis.transcript
        overlay.analysis = analysis; overlay.selectableItemsHighlighted = false
        onAnalysis?(analysis)
        loadingTask?.cancel(); progress.stopAnimation(nil); progress.isHidden = true
        let hideStatus = analysis.hasResults(for: .text) || quiet
        if hideStatus, let shown = loadingShownAt, ProcessInfo.processInfo.systemUptime-shown < 0.5 {
            loadingTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, 0.5-(ProcessInfo.processInfo.systemUptime-shown))))
                guard !Task.isCancelled else { return }; self?.statusSurface.isHidden = true
            }
        } else { statusSurface.isHidden = hideStatus }
        statusKey = analysis.hasResults(for: .text) ? "ocr.select" : "ocr.noText"
    }
    @objc private func retryRecognition() { recognize() }
    private func recognize() {
        guard let image = sourceImage else { return }
        work?.cancel(); loadingTask?.cancel()
        recognitionFinished = false; loadingShownAt = nil; retry.isHidden = true; statusSurface.isHidden = true
        guard ImageAnalyzer.isSupported else {
            statusKey = "ocr.unsupported"; recognitionFinished = true
            statusSurface.isHidden = false; return
        }
        loadingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, !self.recognitionFinished else { return }
            self.loadingShownAt = ProcessInfo.processInfo.systemUptime
            self.statusKey = "ocr.running"; self.statusSurface.isHidden = false
            self.progress.isHidden = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if !self.progress.isHidden { self.progress.startAnimation(nil) }
            self.needsLayout = true
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, !self.recognitionFinished else { return }
            self.statusKey = "ocr.wait"
        }
        work = Task { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let analysis = try await Self.analyzer.analyze(image, orientation: .up, configuration: .init(.text))
                guard !Task.isCancelled, let self else { return }
                Logger(subsystem: "studio.deernova.quick-snap", category: "ocr").notice("analysis-seconds=\(ProcessInfo.processInfo.systemUptime-started, privacy: .public)")
                self.apply(analysis)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loadingTask?.cancel(); self.progress.stopAnimation(nil); self.progress.isHidden = true
                self.recognitionFinished = true; self.statusKey = "ocr.failed"
                self.statusSurface.isHidden = false; self.retry.isHidden = false; self.needsLayout = true
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("Not supported") }
    deinit { work?.cancel(); loadingTask?.cancel() }
    func stop() { loadingTask?.cancel(); progress.stopAnimation(nil); work?.cancel(); work = nil; overlay.analysis = nil; feedback.hide() }
    override func layout() {
        super.layout()
        let left: CGFloat = progress.isHidden ? 10 : 32
        let right: CGFloat = retry.isHidden ? 10 : 64
        let width = min(bounds.width, ceil(status.intrinsicContentSize.width) + left + right)
        statusSurface.frame = NSRect(x: max(0, (bounds.width-width)/2), y: max(0, bounds.height-40), width: width, height: 32)
        progress.frame = NSRect(x: 8, y: 8, width: 16, height: 16)
        status.frame = NSRect(x: left, y: 8, width: max(0, width - left - right), height: 16)
        retry.frame = NSRect(x: width-60, y: 4, width: 56, height: 24)
    }
    @discardableResult func copyText(allIfUnselected: Bool, pasteboard: NSPasteboard = .general) -> Bool {
        let selected = overlay.selectedText
        let text = selected.isEmpty && allIfUnselected ? recognizedText : selected
        return writeText(text, to: pasteboard)
    }
    @discardableResult private func writeText(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            if pasteboard === NSPasteboard.general { feedback.showHint(L10n.text("status.copyFailed")) }
            return false
        }
        NotificationCenter.default.post(name: .didCopyImageText, object: pasteboard)
        if pasteboard === NSPasteboard.general { feedback.showCopied() }
        return true
    }
    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        if event.keyCode == 53 { onCancel?(); return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            if let onConfirm { onConfirm() } else { copyText(allIfUnselected: true) }; return false
        }
        if event.modifierFlags.contains(.command), event.keyCode == 8 {
            copyText(allIfUnselected: false); return false
        }
        if event.modifierFlags.contains(.command), event.keyCode == 6, let onUndo {
            onUndo(); return false
        }
        return true
    }
    func overlayView(_ overlayView: ImageAnalysisOverlayView, updatedMenuFor menu: NSMenu, for event: NSEvent, at point: CGPoint) -> NSMenu {
        let result = NSMenu()
        let copy = NSMenuItem(title: L10n.text("action.copyText"), action: #selector(copySelected), keyEquivalent: "")
        copy.target = self; copy.isEnabled = !overlay.selectedText.isEmpty
        result.autoenablesItems = false; result.addItem(copy)
        let all = NSMenuItem(title: L10n.text("ocr.copyAll"), action: #selector(copyAll), keyEquivalent: "")
        all.target = self; all.isEnabled = !recognizedText.isEmpty; result.addItem(all)
        return result
    }
    @objc private func copySelected() { copyText(allIfUnselected: false) }
    @objc private func copyAll() { writeText(recognizedText, to: .general) }
}
