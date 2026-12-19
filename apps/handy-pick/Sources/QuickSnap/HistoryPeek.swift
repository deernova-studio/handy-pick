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

/// A hover card is intentionally separate from the interactive OCR and annotation window.
@MainActor final class HistoryPeek {
    private let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)

    init() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.hasShadow = true
        window.level = .popUpMenu
        window.collectionBehavior = [.transient, .fullScreenAuxiliary]
    }

    func hide() {
        window.orderOut(nil)
        window.contentView = nil
    }

    func show(_ entry: ClipboardHistory.Entry, at row: NSRect, nextTo parent: NSPanel) {
        guard parent.isVisible, let screen = parent.screen else { return }
        let safe = screen.visibleFrame.insetBy(dx: 10, dy: 10)
        let left = parent.frame.minX - safe.minX
        let right = safe.maxX - parent.frame.maxX
        let isLeft = left >= 352 || left >= right
        let width = min(364, max(left, right) - 10)
        guard width > 238 else { return }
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
            details = "\(text.utf8.count.formatted()) 字节"
        case .image(let data, let type):
            guard let thumb = HistoryThumbnail.image(for: entry, maxPixel: 740) else { return }
            let image = NSImageView(image: thumb)
            image.imageScaling = .scaleProportionallyUpOrDown
            image.frame.size = NSSize(width: inner, height: min(232, max(76, inner * thumb.size.height / thumb.size.width)))
            body = image
            details = (type == NSPasteboard.PasteboardType.png.rawValue ? "PNG" : "TIFF") +
                " · " + ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        }
        let height = body.frame.height + 119
        let x = isLeft ? parent.frame.minX - width - 10 : parent.frame.maxX + 10
        let y = max(safe.minY, min(row.midY - height / 2, safe.maxY - height))
        let frame = NSRect(x: x, y: y, width: width, height: height).integral
        let card = PaperlightGlass(frame: NSRect(origin: .zero, size: frame.size), radius: 14)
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
        let date: (Date) -> String = { $0.formatted(date: .abbreviated, time: .shortened) }
        line([entry.source, details, entry.pinned ? "已固定" : nil].compactMap { $0 }.joined(separator: "  ·  "), y: 69, strong: true)
        line("首次复制    \(date(entry.firstCopiedAt))", y: 49)
        line("最近复制    \(date(entry.lastCopiedAt))", y: 30)
        line("已复制 \(entry.copyCount) 次  ·  右键打开完整预览", y: 10)
        window.setFrame(frame, display: false)
        window.contentView = card
        window.orderFrontRegardless()
    }
}
