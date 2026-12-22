import AppKit
import QuickSnapCore

/// A session-only preview. Opening it never reads or writes the system clipboard.
@MainActor final class HistoryPreview: NSObject, NSWindowDelegate {
    private(set) var entryID: UUID?
    private(set) var window: NSPanel?
    var onDismiss: (() -> Void)?
    var onFocusChange: (() -> Void)?
    var onEditedImage: ((CGImage) -> Void)?
    var onDesktopPin: ((CGImage, UUID) -> Void)?
    var imageIndex: ImageTextIndex?
    private var searchWords: [String] = []
    /// Looks up the latest entry when stepping, so no image data is kept here.
    var resolve: ((UUID) -> ClipboardHistory.Entry?)?
    /// Space or Esc: called after the preview has closed.
    var onReturnToList: ((UUID) -> Void)?
    /// Return: called after the preview has closed; `true` means Option was held.
    var onSelect: ((UUID, Bool) -> Void)?

    var pasteByDefault = false { didSet { updateStatus() } }
    private var orderedIDs: [UUID] = []
    private var host: NSView?
    private var statusLabel: NSTextField?
    private var imageEditor: HistoryImageEditor?
    private static let footerHeight: CGFloat = 30

    func show(_ entry: ClipboardHistory.Entry, orderedIDs: [UUID], screen: NSScreen?, searchWords: [String] = []) {
        self.orderedIDs = orderedIDs
        self.searchWords = searchWords
        if let panel = window {
            // Reuse the open window: swap content in place and keep its frame.
            display(entry, animated: true)
            if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            return
        }
        let target = screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = target?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 700)
        let size = NSSize(width: max(320, min(1040, visible.width - 80)), height: max(240, min(760, visible.height - 80)))
        let panel = PreviewPanel(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = L10n.text("preview.title"); panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = Paperlight.canvas
        panel.level = .floating; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.minSize = NSSize(width: 320, height: 240)
        panel.delegate = self
        panel.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }

        let root = PaperlightSurface(frame: NSRect(origin: .zero, size: size))
        let area = NSView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height - Self.footerHeight))
        area.autoresizingMask = [.width, .height]
        area.wantsLayer = true
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 16, y: size.height - Self.footerHeight + 7, width: size.width - 32, height: 16)
        label.autoresizingMask = [.width, .minYMargin]
        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        root.addSubview(area)
        root.addSubview(label)
        panel.contentView = root
        host = area
        statusLabel = label

        panel.setFrameOrigin(NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.midY - panel.frame.height / 2))
        window = panel
        display(entry, animated: false)
        panel.makeKeyAndOrderFront(nil)
        focusContent()
    }

    static func contentView(for content: ClipboardHistory.Content, size: NSSize,
                            onDesktopPin: ((CGImage) -> Void)? = nil) -> NSView {
        let root = PaperlightSurface(frame: NSRect(origin: .zero, size: size))
        switch content {
        case .image(let data, _):
            if let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return HistoryImageEditor(image: image, size: size, onDesktopPin: onDesktopPin)
            }
            let image = NSImageView(frame: root.bounds.insetBy(dx: 16, dy: 16))
            image.image = NSImage(data: data)
            image.imageScaling = .scaleProportionallyUpOrDown
            image.imageAlignment = .alignCenter
            image.autoresizingMask = [.width, .height]
            image.setAccessibilityLabel(L10n.text("preview.image"))
            root.addSubview(image)
        case .text(let string):
            let scroll = NSScrollView(frame: root.bounds.insetBy(dx: 16, dy: 16))
            scroll.autoresizingMask = [.width, .height]
            scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
            text.isEditable = false; text.isSelectable = true; text.isRichText = false
            text.drawsBackground = false; text.textColor = Paperlight.ink
            text.font = .systemFont(ofSize: 15)
            text.textContainerInset = NSSize(width: 8, height: 8)
            text.isVerticallyResizable = true; text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.minSize = NSSize(width: 0, height: scroll.contentSize.height)
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = true
            text.string = string
            text.setAccessibilityLabel(L10n.text("preview.text"))
            scroll.documentView = text
            root.addSubview(scroll)
        }
        return root
    }

    func retainOnly(_ ids: Set<UUID>) {
        orderedIDs.removeAll { !ids.contains($0) }
        if let entryID, !ids.contains(entryID) { dismiss() } else { updateStatus() }
    }

    func dismiss() {
        guard let panel = window else { return }
        panel.close()
    }

    // MARK: Content

    /// Swaps the previewed entry inside the existing window. Removing the old
    /// editor from the window ends its OCR work (see SelectionView.viewWillMove).
    private func display(_ entry: ClipboardHistory.Entry, animated: Bool) {
        guard let panel = window, let host else { return }
        entryID = entry.id
        let pin: ((CGImage) -> Void)? = onDesktopPin.map { action in
            { [weak self, id = entry.id] image in
                self?.dismiss()
                action(image, id)
            }
        }
        let content = Self.contentView(for: entry.content, size: host.bounds.size, onDesktopPin: pin)
        if let editor = (content as? HistoryImageEditor)?.editor, let imageIndex {
            imageIndex.prioritize(entry.id)
            editor.searchHighlights = imageIndex.matchingLines(for: entry.id, words: searchWords).map(\.box)
            editor.cachedAnalysis = imageIndex.cachedAnalysis(for: entry.id)
            editor.onOriginalAnalysis = { [weak imageIndex, id = entry.id] analysis in
                imageIndex?.remember(analysis, for: id)
            }
        }
        content.frame = host.bounds
        content.autoresizingMask = [.width, .height]
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            host.layer?.add(fade, forKey: "previewSwitch")
        }
        host.subviews.forEach { $0.removeFromSuperview() }
        host.addSubview(content)

        var minWidth: CGFloat = 320
        imageEditor = content as? HistoryImageEditor
        if let imageEditor {
            minWidth = max(minWidth, imageEditor.editor.toolbarContentWidth + 32)
            imageEditor.editor.onComplete = { [weak self] image in
                guard let self else { return }
                self.dismiss()
                if let image { self.onEditedImage?(image) }
            }
        }
        panel.minSize = NSSize(width: minWidth, height: 240)
        if panel.frame.width < minWidth {
            var frame = panel.frame
            frame.origin.x -= (minWidth - frame.width) / 2
            frame.size.width = minWidth
            panel.setFrame(frame, display: true)
        }
        if panel.isVisible { focusContent() }
        updateStatus()
    }

    private func focusContent() {
        guard let panel = window else { return }
        if let imageEditor {
            panel.makeFirstResponder(imageEditor.editor)
        } else {
            let text = host?.subviews.first?.subviews.compactMap { ($0 as? NSScrollView)?.documentView }.first
            panel.makeFirstResponder(text)
        }
    }

    private func updateStatus() {
        guard let entryID, let index = orderedIDs.firstIndex(of: entryID) else {
            statusLabel?.stringValue = ""
            return
        }
        let actions = pasteByDefault ? L10n.text("preview.pasteFirst") : L10n.text("preview.copyFirst")
        let arrows = orderedIDs.count > 1 ? L10n.text("preview.switch") : ""
        let favorite = resolve?(entryID)?.isFavorite == true ? L10n.text("preview.favorite") + "　" : ""
        statusLabel?.stringValue = favorite + L10n.format("preview.guide", index + 1, orderedIDs.count, arrows, actions)
    }

    /// Moves to the nearest entry that still exists; stays put at either end.
    private func step(_ delta: Int) {
        guard let entryID, var index = orderedIDs.firstIndex(of: entryID) else { return }
        index += delta
        while orderedIDs.indices.contains(index) {
            if let entry = resolve?(orderedIDs[index]) {
                display(entry, animated: true)
                return
            }
            index += delta
        }
    }

    // MARK: Keyboard

    /// Only sees key-downs sent to the preview window itself. Returns true when
    /// the event was consumed; everything else continues to the first responder.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let panel = window, let id = entryID else { return false }
        // Drawing, unfinished annotations and OCR selections keep their own keys.
        if imageEditor?.editor.ownsPreviewKeys == true { return false }
        if let text = panel.firstResponder as? NSTextView, text.isEditable || text.hasMarkedText() { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 49, 53:
            guard flags.isEmpty else { return false }
            if !event.isARepeat {
                let returnToList = onReturnToList
                dismiss()
                returnToList?(id)
            }
            return true
        case 36, 76:
            guard flags.subtracting(.option).isEmpty else { return false }
            if !event.isARepeat {
                dismiss()
                onSelect?(id, flags.contains(.option))
            }
            return true
        case 123, 126:
            guard flags.isEmpty else { return false }
            step(-1)
            return true
        case 124, 125:
            guard flags.isEmpty else { return false }
            step(1)
            return true
        default:
            return false
        }
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { onFocusChange?() }
    func windowDidResignKey(_ notification: Notification) { onFocusChange?() }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil; entryID = nil
        host = nil; statusLabel = nil; imageEditor = nil
        orderedIDs = []
        onReturnToList = nil
        searchWords = []
        onDismiss?()
    }
}

private final class PreviewPanel: NSPanel {
    /// Returns true to consume a key-down before the responder chain sees it.
    var keyHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { close() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }
}
