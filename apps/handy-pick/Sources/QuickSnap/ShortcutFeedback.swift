import AppKit

/// Feedback beside the pointer without taking focus or intercepting clicks.
@MainActor final class ShortcutFeedback {
    private let panel: NSPanel
    private let symbol = NSImageView(frame: NSRect(x: 12, y: 9, width: 14, height: 14))
    private let label = NSTextField(labelWithString: L10n.text("status.copied"))
    private var dismissal: DispatchWorkItem?

    init() {
        panel = FeedbackPanel(contentRect: NSRect(x: 0, y: 0, width: 96, height: 32),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none

        let background = PaperlightGlass(frame: NSRect(x: 0, y: 0, width: 96, height: 32), radius: 16)
        background.autoresizingMask = [.width, .height]
        background.content.addSubview(symbol)
        label.font = Paperlight.label
        label.textColor = Paperlight.ink
        label.alignment = .left
        label.frame = NSRect(x: 34, y: 9, width: 48, height: 16)
        background.content.addSubview(label)
        panel.contentView = background
    }

    func showCopied() {
        show(L10n.text("status.copied"), icon: "checkmark.circle.fill", tint: Paperlight.success, duration: 0.9)
    }

    func showHint(_ message: String) {
        show(message, icon: "info.circle", tint: Paperlight.secondary, duration: 2)
    }

    private func show(_ message: String, icon: String, tint: NSColor, duration: TimeInterval) {
        dismissal?.cancel()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let bounds = screen?.visibleFrame else { return }
        symbol.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        symbol.contentTintColor = tint
        label.stringValue = message
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 34, y: 9)
        panel.setContentSize(NSSize(width: max(96, label.frame.maxX + 12), height: 32))
        let size = panel.frame.size
        // Offset from the pointer so the confirmation does not cover the selected text.
        let x = min(max(mouse.x + 16, bounds.minX + 6), bounds.maxX - size.width - 6)
        let y = min(max(mouse.y - size.height - 16, bounds.minY + 6), bounds.maxY - size.height - 6)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
        dismissal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        panel.orderOut(nil)
    }
}

private final class FeedbackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
