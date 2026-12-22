import AppKit

/// Floating image pins. Images and every pin state live in memory only.
@MainActor final class DesktopPins {
    /// A monitor with a thumbtack, shared by capture, image preview and history.
    static let icon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.labelColor.set()
            let display = NSBezierPath()
            display.lineWidth = 1.35
            display.lineCapStyle = .round
            display.move(to: NSPoint(x: 9, y: 4))
            display.line(to: NSPoint(x: 3, y: 4))
            display.curve(to: NSPoint(x: 1, y: 6), controlPoint1: NSPoint(x: 1.7, y: 4), controlPoint2: NSPoint(x: 1, y: 4.7))
            display.line(to: NSPoint(x: 1, y: 11))
            display.curve(to: NSPoint(x: 3, y: 13), controlPoint1: NSPoint(x: 1, y: 12.3), controlPoint2: NSPoint(x: 1.7, y: 13))
            display.line(to: NSPoint(x: 13, y: 13))
            display.curve(to: NSPoint(x: 15, y: 11), controlPoint1: NSPoint(x: 14.3, y: 13), controlPoint2: NSPoint(x: 15, y: 12.3))
            display.line(to: NSPoint(x: 15, y: 9.5))
            display.move(to: NSPoint(x: 8, y: 13))
            display.line(to: NSPoint(x: 8, y: 16))
            display.move(to: NSPoint(x: 5, y: 16))
            display.line(to: NSPoint(x: 11, y: 16))
            display.move(to: NSPoint(x: 13, y: 5.5))
            display.line(to: NSPoint(x: 10, y: 9))
            display.stroke()

            let pin = NSBezierPath()
            pin.move(to: NSPoint(x: 14, y: 0.5))
            pin.line(to: NSPoint(x: 18, y: 4))
            pin.line(to: NSPoint(x: 16.5, y: 4.4))
            pin.line(to: NSPoint(x: 14.6, y: 6.5))
            pin.line(to: NSPoint(x: 14.6, y: 9))
            pin.line(to: NSPoint(x: 9.5, y: 4.5))
            pin.line(to: NSPoint(x: 12, y: 4.2))
            pin.line(to: NSPoint(x: 13.9, y: 2))
            pin.close()
            pin.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    var onCopy: ((CGImage) -> Void)?
    var onFocusChange: (() -> Void)?
    private var pins: [PinPanel] = []
    private(set) var isHidden = false

    var isEmpty: Bool { pins.isEmpty }
    var hasClickThrough: Bool { pins.contains { $0.ignoresMouseEvents } }
    /// True while a pin in editing mode owns the keyboard.
    var isEditing: Bool { pins.contains { $0.isEditing && $0.isKeyWindow } }

    func refreshLanguage() {
        pins.forEach { $0.refreshLanguage() }
    }

    func show(_ image: CGImage, sourceID: UUID? = nil) {
        // Without any screen there is nowhere to place a pin.
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else {
            NSSound.beep()
            return
        }
        if isHidden { toggleHidden() }
        let visible = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let natural = NSSize(width: CGFloat(image.width) / screen.backingScaleFactor,
                             height: CGFloat(image.height) / screen.backingScaleFactor)
        let fit = min(visible.width * 0.55 / natural.width, visible.height * 0.65 / natural.height,
                      max(1, 160 / max(natural.width, natural.height)))
        let size = NSSize(width: max(24, natural.width * fit), height: max(24, natural.height * fit))
        // Stagger new pins so several images never land exactly on top of each other.
        let step = CGFloat(pins.count % 8) * 26
        let origin = NSPoint(x: min(max(visible.midX - size.width / 2 + step, visible.minX), visible.maxX - size.width),
                             y: min(max(visible.midY - size.height / 2 - step, visible.minY), visible.maxY - size.height))

        let pin = PinPanel(image: image, sourceID: sourceID, frame: NSRect(origin: origin, size: size))
        pin.onCopy = { [weak self] copied in self?.onCopy?(copied) }
        pin.onFocusChange = { [weak self] in self?.onFocusChange?() }
        pin.onClose = { [weak self, weak pin] in
            if let pin { self?.close(pin) }
        }
        pins.append(pin)
        pin.orderFrontRegardless()
        pin.flash(L10n.text("pins.guide"))
    }

    func toggleHidden() {
        isHidden.toggle()
        for pin in pins {
            if isHidden { pin.orderOut(nil) } else { pin.orderFrontRegardless() }
        }
    }

    func restoreInteraction() {
        for pin in pins where pin.ignoresMouseEvents {
            pin.ignoresMouseEvents = false
            pin.flash(L10n.text("pins.restored"))
        }
    }

    func closeAll() {
        let all = pins
        pins.removeAll()
        isHidden = false
        all.forEach { $0.close() }
    }

    /// Closes pins whose history entry was deleted. Pins from screenshots have no ID and stay.
    func retainOnly(_ ids: Set<UUID>) {
        let orphaned = pins.filter { pin in pin.sourceID.map { !ids.contains($0) } ?? false }
        orphaned.forEach { close($0) }
    }

    private func close(_ pin: PinPanel) {
        pins.removeAll { $0 === pin }
        if pins.isEmpty { isHidden = false }
        pin.close()
    }
}

/// One pinned image. Passive by default; becomes key only while editing.
private final class PinPanel: NSPanel {
    private var image: CGImage
    let sourceID: UUID?
    private(set) var isEditing = false
    var onClose: (() -> Void)?
    var onCopy: ((CGImage) -> Void)?
    var onFocusChange: (() -> Void)?
    private var opacity: CGFloat = 1
    private var pinFrame = NSRect.zero
    private weak var editor: SelectionView?
    private weak var backButton: NSButton?
    private weak var editorHint: NSTextField?

    override var canBecomeKey: Bool { isEditing }
    override var canBecomeMain: Bool { false }

    init(image: CGImage, sourceID: UUID?, frame: NSRect) {
        self.image = image
        self.sourceID = sourceID
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        installPinView()
    }

    override func becomeKey() { super.becomeKey(); onFocusChange?() }
    override func resignKey() { super.resignKey(); onFocusChange?() }

    override func close() {
        super.close()
        // Leaving the window also stops any text recognition the editor started.
        contentView = nil
    }

    func flash(_ text: String) { (contentView as? PinView)?.flash(text) }

    private func installPinView() {
        let view = PinView(image: image, frame: NSRect(origin: .zero, size: frame.size))
        view.pin = self
        view.autoresizingMask = [.width, .height]
        contentView = view
        invalidateShadow()
    }

    private var aspect: CGFloat { CGFloat(image.height) / CGFloat(image.width) }

    // MARK: Pin interactions

    func zoom(by event: NSEvent) {
        guard !isEditing, event.scrollingDeltaY != 0 else { return }
        let factor = 1 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
        guard let area = screen?.visibleFrame.insetBy(dx: 8, dy: 8) else { return }
        let maxWidth = min(area.width, area.height / aspect)
        let minWidth = min(maxWidth, 96 / max(1, aspect))
        let oldWidth = min(frame.width, frame.height / aspect)
        let width = min(max(oldWidth * factor, minWidth), maxWidth)
        let w = max(24, width), h = max(24, width * aspect)
        let x = min(max(area.minX, frame.midX - w / 2), area.maxX - w)
        let y = min(max(area.minY, frame.midY - h / 2), area.maxY - h)
        setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(item(L10n.text("pins.edit"), #selector(beginEditing)))
        menu.addItem(item(L10n.text("action.copyImage"), #selector(copyImage)))
        let opacityItem = NSMenuItem(title: L10n.text("pins.opacity"), action: nil, keyEquivalent: "")
        let levels = NSMenu()
        for percent in [100, 75, 50, 25] {
            let level = item("\(percent)%", #selector(setOpacity(_:)))
            level.tag = percent
            level.state = Int((opacity * 100).rounded()) == percent ? .on : .off
            levels.addItem(level)
        }
        opacityItem.submenu = levels
        menu.addItem(opacityItem)
        menu.addItem(item(L10n.text("pins.clickThrough"), #selector(enableClickThrough)))
        menu.addItem(.separator())
        menu.addItem(item(L10n.text("action.close"), #selector(closePin)))
        return menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func copyImage() {
        onCopy?(image)
    }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        opacity = CGFloat(sender.tag) / 100
        alphaValue = opacity
    }

    @objc private func enableClickThrough() {
        ignoresMouseEvents = true
        flash(L10n.text("pins.passthrough"))
    }

    @objc private func closePin() { onClose?() }

    // MARK: Text selection and annotation

    @objc private func beginEditing() {
        guard !isEditing, let visible = (screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 20, dy: 20) else { return }
        pinFrame = frame
        let bar: CGFloat = 36
        var size = NSSize(width: min(max(frame.width + 32, 460), visible.width),
                          height: min(max(frame.height + 88, 320) + bar, visible.height))
        let editorView = HistoryImageEditor(image: image, size: NSSize(width: size.width, height: size.height - bar))
        let minWidth = editorView.editor.toolbarContentWidth + 32
        size.width = max(size.width, minWidth)

        let root = PaperlightSurface(frame: NSRect(origin: .zero, size: size))
        editorView.frame = NSRect(x: 0, y: bar, width: size.width, height: size.height - bar)
        editorView.autoresizingMask = [.width, .height]
        let back = NSButton(title: "", target: self, action: #selector(cancelEditing))
        back.bezelStyle = .rounded
        back.controlSize = .small
        let tip = NSTextField(labelWithString: "")
        tip.font = .systemFont(ofSize: 11.5)
        tip.textColor = .secondaryLabelColor
        tip.autoresizingMask = [.minXMargin]
        [editorView, back, tip].forEach { root.addSubview($0) }
        editor = editorView.editor
        backButton = back
        editorHint = tip
        refreshEditorBar()
        editorView.editor.onComplete = { [weak self] edited in self?.endEditing(with: edited) }

        isEditing = true
        ignoresMouseEvents = false
        alphaValue = 1
        let target = NSRect(x: min(max(frame.midX - size.width / 2, visible.minX), max(visible.minX, visible.maxX - size.width)),
                            y: min(max(frame.midY - size.height / 2, visible.minY), max(visible.minY, visible.maxY - size.height)),
                            width: size.width, height: size.height)
        // Resize first so the editor is laid out once, at its final size.
        setFrame(target, display: false)
        contentView = root
        minSize = NSSize(width: minWidth, height: 240)
        invalidateShadow()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(editorView.editor)
    }

    func refreshLanguage() {
        (contentView as? PinView)?.setAccessibilityLabel(L10n.text("labs.pins"))
        guard isEditing else { return }
        refreshEditorBar()
        editor?.refreshLanguage()
    }

    private func refreshEditorBar() {
        guard let back = backButton, let tip = editorHint, let root = tip.superview else { return }
        back.title = L10n.text("pins.back")
        back.sizeToFit()
        back.frame.origin = NSPoint(x: 14, y: 20 - back.frame.height / 2)
        tip.stringValue = L10n.text("pins.confirm")
        tip.sizeToFit()
        tip.frame.origin = NSPoint(x: root.bounds.width - tip.frame.width - 16, y: 20 - tip.frame.height / 2)
    }

    @objc private func cancelEditing() { endEditing(with: nil) }

    /// `edited` is nil when the user cancels; the pin then keeps its previous image.
    private func endEditing(with edited: CGImage?) {
        guard isEditing else { return }
        isEditing = false
        if let edited { image = edited }
        // Ordering out gives the keyboard back before the pin returns as a passive window.
        orderOut(nil)
        minSize = .zero
        setFrame(pinFrame, display: false)
        installPinView()
        alphaValue = opacity
        orderFrontRegardless()
        if let edited { onCopy?(edited) }
    }
}

/// Draws the image and forwards pin gestures. Never used while editing.
private final class PinView: NSImageView {
    weak var pin: PinPanel?
    private let hint = NSTextField(labelWithString: "")
    private var hintTask: Task<Void, Never>?

    init(image: CGImage, frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        self.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityLabel(L10n.text("labs.pins"))
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.22).cgColor

        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .white
        hint.alignment = .center
        hint.lineBreakMode = .byTruncatingTail
        hint.drawsBackground = true
        hint.backgroundColor = NSColor.black.withAlphaComponent(0.62)
        hint.wantsLayer = true
        hint.layer?.cornerRadius = 6
        hint.layer?.masksToBounds = true
        hint.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        hint.isHidden = true
        addSubview(hint)
    }

    required init?(coder: NSCoder) { fatalError("Not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { pin?.onClose?() } else { window?.performDrag(with: event) }
    }

    override func scrollWheel(with event: NSEvent) { pin?.zoom(by: event) }

    override func menu(for event: NSEvent) -> NSMenu? { pin?.makeMenu() }

    /// Shows a short, self-dismissing note at the bottom of the pin.
    func flash(_ text: String) {
        hint.stringValue = text
        hint.sizeToFit()
        let width = min(max(0, bounds.width - 12), hint.frame.width + 14)
        hint.frame = NSRect(x: (bounds.width - width) / 2, y: 8, width: width, height: 18)
        hint.alphaValue = 1
        hint.isHidden = false
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_800_000_000)
            } catch {
                return // A newer hint replaced this one.
            }
            guard let self else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.25
                self.hint.animator().alphaValue = 0
            }
            if !Task.isCancelled { self.hint.isHidden = true }
        }
    }
}
