import AppKit
import ImageIO
import QuickSnapCore

@MainActor enum HistoryThumbnail {
    private static let cache: NSCache<NSString, NSImage> = {
        let images = NSCache<NSString, NSImage>()
        images.totalCostLimit = 16 * 1024 * 1024
        return images
    }()

    static func image(for entry: ClipboardHistory.Entry, maxPixel: Int) -> NSImage? {
        let key = "\(entry.id)-\(maxPixel)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard case .image(let data, _) = entry.content,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = NSImage(cgImage: thumbnail, size: .zero)
        cache.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height)
        return image
    }

    static func clear() { cache.removeAllObjects() }
}

extension ClipboardHistory.Entry {
    var stateLabels: [String] {
        [isFavorite ? L10n.text("preview.favorite") : nil, pinnedAt != nil ? L10n.text("preview.pinned") : nil].compactMap { $0 }
    }
}

/// Small arrow that ties the card to the hovered row.
private final class PeekArrow: NSView {
    static let size = NSSize(width: 9, height: 20)
    var pointsRight = true { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height
        let base: CGFloat = pointsRight ? 0 : w
        let tip: CGFloat = pointsRight ? w - 0.5 : 0.5
        let path = NSBezierPath()
        path.move(to: NSPoint(x: base, y: 0))
        path.curve(to: NSPoint(x: tip, y: h / 2), controlPoint1: NSPoint(x: base, y: h * 0.22), controlPoint2: NSPoint(x: tip, y: h * 0.36))
        path.curve(to: NSPoint(x: base, y: h), controlPoint1: NSPoint(x: tip, y: h * 0.64), controlPoint2: NSPoint(x: base, y: h * 0.78))
        NSColor.windowBackgroundColor.withAlphaComponent(0.86).setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}

/// A hover card is intentionally separate from the interactive OCR and annotation window.
@MainActor final class HistoryPeek {
    private let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
    private let root = NSView()
    private let arrow = PeekArrow(frame: NSRect(origin: .zero, size: PeekArrow.size))
    /// Bumped by every show and hide so stale completions cannot close newer content.
    private var generation = 0

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.hasShadow = true
        window.level = .popUpMenu
        window.animationBehavior = .none
        window.collectionBehavior = [.transient, .fullScreenAuxiliary]
        root.wantsLayer = true
        root.addSubview(arrow)
        window.contentView = root
    }

    func hide(animated: Bool = true) {
        guard window.isVisible else { return }
        generation += 1
        let token = generation
        guard animated, !reduceMotion else { finishHide(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.generation == token else { return }
                self.finishHide()
            }
        })
    }

    private func finishHide() {
        window.orderOut(nil)
        root.subviews.filter { $0 !== arrow }.forEach { $0.removeFromSuperview() }
    }

    func show(_ entry: ClipboardHistory.Entry, at row: NSRect, nextTo parent: NSPanel) {
        guard parent.isVisible, let screen = parent.screen else { return }
        let safe = screen.visibleFrame.insetBy(dx: 10, dy: 10)
        let arrowSize = PeekArrow.size
        let gap: CGFloat = 2
        let left = parent.frame.minX - safe.minX
        let right = safe.maxX - parent.frame.maxX
        let isLeft = left >= 352 || left >= right
        let width = floor(min(364, (isLeft ? left : right) - arrowSize.width - gap))
        guard width > 238 else { hide(); return }
        let inset: CGFloat = 14
        let inner = width - 2 * inset
        let body: NSView
        let details: String
        switch entry.content {
        case .text(let text):
            let sample = text.prefix(1200)
            let label = NSTextField(wrappingLabelWithString: String(sample) + (text.endIndex == sample.endIndex ? "" : "…"))
            label.font = .systemFont(ofSize: 14)
            label.maximumNumberOfLines = 12
            label.lineBreakMode = .byTruncatingTail
            label.preferredMaxLayoutWidth = inner
            label.frame.size = NSSize(width: inner, height: min(220, max(24, ceil(label.fittingSize.height))))
            body = label
            details = text.utf8.count.formatted(.byteCount(style: .file, allowedUnits: .bytes).locale(AppLanguage.selected.locale))
        case .image(let data, let type):
            guard let thumb = HistoryThumbnail.image(for: entry, maxPixel: 740) else { hide(); return }
            let image = NSImageView(image: thumb)
            image.imageScaling = .scaleProportionallyUpOrDown
            image.frame.size = NSSize(width: inner, height: min(232, max(76, inner * thumb.size.height / thumb.size.width)))
            body = image
            details = (type == NSPasteboard.PasteboardType.png.rawValue ? "PNG" : "TIFF") +
                " · " + data.count.formatted(.byteCount(style: .file).locale(AppLanguage.selected.locale))
        }
        let height = ceil(body.frame.height + 119)
        let x = isLeft ? parent.frame.minX - gap - arrowSize.width - width : parent.frame.maxX + gap
        let y = max(safe.minY, min(row.midY - height / 2, safe.maxY - height))
        let frame = NSRect(x: round(x), y: round(y), width: width + arrowSize.width, height: height)

        let card = PaperlightGlass(frame: NSRect(x: 0, y: 0, width: width, height: height), radius: 14)
        body.frame.origin = NSPoint(x: inset, y: 105)
        card.content.addSubview(body)
        let divider = NSBox(frame: NSRect(x: inset, y: 94, width: inner, height: 1))
        divider.boxType = .separator
        card.content.addSubview(divider)
        func line(_ text: String, y: CGFloat, strong: Bool = false) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 12, weight: strong ? .medium : .regular)
            label.textColor = strong ? .labelColor : .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.frame = NSRect(x: inset, y: y, width: inner, height: 16)
            card.content.addSubview(label)
        }
        let date: (Date) -> String = { $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLanguage.selected.locale)) }
        line(([entry.source, details].compactMap { $0 } + entry.stateLabels).joined(separator: "  ·  "), y: 69, strong: true)
        line(L10n.format("preview.first", date(entry.firstCopiedAt)), y: 49)
        line(L10n.format("preview.last", date(entry.lastCopiedAt)), y: 30)
        line(L10n.format("preview.copies", entry.copyCount), y: 10)

        // Keep the arrow on the hovered row even when the card is clamped to a screen edge.
        let reach = 14 + arrowSize.height / 2
        let arrowY = min(max(row.midY - frame.minY, reach), height - reach)
        let arrowFrame = NSRect(x: isLeft ? width : 0, y: arrowY - arrowSize.height / 2,
                                width: arrowSize.width, height: arrowSize.height)
        present(card, frame: frame, cardX: isLeft ? 0 : arrowSize.width, isLeft: isLeft, arrowFrame: arrowFrame)
    }

    private func present(_ card: NSView, frame: NSRect, cardX: CGFloat, isLeft: Bool, arrowFrame: NSRect) {
        generation += 1
        let reduce = reduceMotion
        let fresh = !window.isVisible
        let old = root.subviews.filter { $0 !== arrow }
        arrow.pointsRight = isLeft
        if fresh {
            // Start a few points nearer the panel, then drift outward while fading in.
            old.forEach { $0.removeFromSuperview() }
            window.alphaValue = reduce ? 1 : 0
            window.setFrame(reduce ? frame : frame.offsetBy(dx: isLeft ? 5 : -5, dy: 0), display: false)
            arrow.frame = arrowFrame
        } else {
            card.alphaValue = 0
        }
        // The card follows the window height, so resizing between rows stays in one motion.
        card.frame = NSRect(x: cardX, y: 0, width: card.frame.width, height: root.bounds.height)
        card.autoresizingMask = [.height]
        root.addSubview(card, positioned: .below, relativeTo: arrow)
        if fresh { window.orderFrontRegardless() }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduce ? 0 : (fresh ? 0.18 : 0.16)
            context.timingFunction = CAMediaTimingFunction(name: fresh ? .easeOut : .easeInEaseOut)
            window.animator().alphaValue = 1
            window.animator().setFrame(frame, display: true)
            if !fresh {
                card.animator().alphaValue = 1
                old.forEach { $0.animator().alphaValue = 0 }
                arrow.animator().frame = arrowFrame
            }
        }, completionHandler: {
            MainActor.assumeIsolated { [weak self] in
                old.forEach { $0.removeFromSuperview() }
                self?.window.invalidateShadow()
            }
        })
    }
}
