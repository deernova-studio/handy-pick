import AppKit
import QuickSnapCore

/// A nonactivating panel keeps the current app as the shortcut's target.
final class ShortcutPanel: NSPanel {
    var onVisibilityChange: (() -> Void)?
    var toggleBinding: ShortcutBinding?
    private var anchorRect = NSRect.zero
    private var anchorVisibleFrame: NSRect?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private let editor: ShortcutPopover

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(editor: ShortcutPopover) {
        self.editor = editor
        super.init(contentRect: NSRect(origin: .zero, size: editor.preferredContentSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        level = .popUpMenu; hidesOnDeactivate = false
        collectionBehavior = [.transient, .fullScreenAuxiliary, .moveToActiveSpace]
        animationBehavior = .utilityWindow
        title = AppIdentity.displayName

        editor.loadViewIfNeeded()
        let background = PaperlightGlass(frame: NSRect(origin: .zero, size: editor.preferredContentSize), radius: 14)
        editor.view.frame = background.bounds
        editor.view.autoresizingMask = [.width, .height]
        background.content.addSubview(editor.view)
        contentView = background
        setContentSize(editor.preferredContentSize)
    }

    func resize(to size: NSSize) {
        let top = frame.maxY
        var x = frame.midX - size.width / 2
        if isVisible, let visible = anchorVisibleFrame {
            x = min(max(anchorRect.midX - size.width / 2, visible.minX + 6), visible.maxX - size.width - 6)
        }
        setFrame(NSRect(x: x, y: top-size.height, width: size.width, height: size.height), display: true, animate: false)
    }

    func show(below button: NSStatusBarButton) {
        guard let window = button.window else { return }
        anchorRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? anchorRect
        anchorVisibleFrame = visible
        editor.prepareForDisplay()
        editor.limitHeight(to: anchorRect.minY - visible.minY - 12)
        let x = min(max(anchorRect.midX - frame.width / 2, visible.minX + 6), visible.maxX - frame.width - 6)
        setFrameOrigin(NSPoint(x: x, y: anchorRect.minY - frame.height - 6))
        makeKeyAndOrderFront(nil)
        editor.focusSearch()
        onVisibilityChange?()
        installDismissalMonitors()
    }

    func dismiss() {
        guard isVisible else { return }
        orderOut(nil)
        removeDismissalMonitors()
        editor.didDismiss()
        onVisibilityChange?()
    }

    private func installDismissalMonitors() {
        removeDismissalMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown || event.type == .flagsChanged {
                guard event.window === self else { return event }
                if let text = self.firstResponder as? NSTextView, text.hasMarkedText() { return event }
                if self.editor.handleKey(event) { return nil }
                if event.type == .keyDown, event.keyCode == 53 ||
                    self.toggleBinding?.matchesKey(event.keyCode, flags: UInt64(event.modifierFlags.rawValue)) == true {
                    self.dismiss()
                    return nil
                }
            } else { self.dismissIfOutside() }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.dismissIfOutside()
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.dismiss() }
    }

    private func dismissIfOutside() {
        let point = NSEvent.mouseLocation
        // Let the status button's own action toggle the panel, without reopening it.
        if !frame.contains(point), !anchorRect.contains(point) { dismiss() }
    }

    private func removeDismissalMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        localMonitor = nil; globalMonitor = nil; activationObserver = nil
    }

    deinit { removeDismissalMonitors() }
}
