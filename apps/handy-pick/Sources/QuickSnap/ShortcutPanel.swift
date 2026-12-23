import AppKit
import QuickSnapCore

/// A nonactivating panel keeps the current app as the shortcut's target.
final class ShortcutPanel: NSPanel {
    var onVisibilityChange: (() -> Void)?
    var toggleBinding: ShortcutBinding?
    private var anchorRect = NSRect.zero
    private var anchorVisibleFrame: NSRect?
    private var anchorTop: CGFloat = 0
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private let editor: ShortcutPopover
    /// True while the panel fades out; it is already torn down functionally.
    private var isClosing = false
    private var generation = 0

    /// Use instead of `isVisible`: false as soon as a dismissal starts.
    var isPresented: Bool { isVisible && !isClosing }

    override var canBecomeKey: Bool { !isClosing }
    override var canBecomeMain: Bool { false }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(editor: ShortcutPopover) {
        self.editor = editor
        super.init(contentRect: NSRect(origin: .zero, size: editor.preferredContentSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        level = .popUpMenu; hidesOnDeactivate = false
        collectionBehavior = [.transient, .fullScreenAuxiliary, .moveToActiveSpace]
        animationBehavior = .none
        title = AppIdentity.displayName

        editor.loadViewIfNeeded()
        let radius: CGFloat = 14
        let background = PaperlightGlass(frame: NSRect(origin: .zero, size: editor.preferredContentSize), radius: radius)
        // Clip the entire content tree, including controls that draw outside the glass.
        background.wantsLayer = true
        background.layer?.cornerRadius = radius
        background.layer?.masksToBounds = true
        editor.view.frame = background.bounds
        editor.view.autoresizingMask = [.width, .height]
        background.content.addSubview(editor.view)
        contentView = background
        setContentSize(editor.preferredContentSize)
    }

    /// Keeps the top edge fixed; animates only while the panel is on screen.
    func resize(to size: NSSize) {
        let top = isVisible ? anchorTop : frame.maxY
        var x = frame.midX - size.width / 2
        if isVisible, let visible = anchorVisibleFrame {
            x = min(max(anchorRect.midX - size.width / 2, visible.minX + 6), visible.maxX - size.width - 6)
        }
        let target = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        guard isPresented, !reduceMotion, target != frame else {
            setFrame(target, display: true, animate: false)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(target, display: true)
        }
    }

    func show(below button: NSStatusBarButton, returningTo position: ShortcutPopover.Position? = nil, selected id: UUID? = nil) {
        guard let window = button.window else { return }
        // Cancels a fade-out in flight so a quick second click reopens at once.
        generation += 1
        ignoresMouseEvents = false
        let wasVisible = isVisible

        anchorRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? anchorRect
        anchorVisibleFrame = visible
        anchorTop = anchorRect.minY - 6
        editor.prepareForDisplay(returningTo: position, selected: id)
        editor.limitHeight(to: anchorRect.minY - visible.minY - 12)
        isClosing = false
        let x = min(max(anchorRect.midX - frame.width / 2, visible.minX + 6), visible.maxX - frame.width - 6)
        let target = NSRect(x: x, y: anchorTop - frame.height, width: frame.width, height: frame.height)
        let reduce = reduceMotion
        if !wasVisible {
            alphaValue = reduce ? 1 : 0
            setFrame(reduce ? target : target.offsetBy(dx: 0, dy: 5), display: false)
        }
        makeKeyAndOrderFront(nil)
        editor.focusSearch()
        onVisibilityChange?()
        installDismissalMonitors()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduce ? 0 : 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            animator().setFrame(target, display: true)
        }
    }

    /// Monitors, focus and the editor stop immediately; only the fade is deferred.
    /// Pass `animated: false` (default) before copy, paste or opening another window.
    func dismiss(animated: Bool = false) {
        guard isVisible else { return }
        if isClosing {
            if !animated { finishDismiss() }
            return
        }
        isClosing = true
        removeDismissalMonitors()
        makeFirstResponder(nil)
        ignoresMouseEvents = true
        editor.willDismiss(animated: animated)
        onVisibilityChange?()

        generation += 1
        let token = generation
        guard animated, !reduceMotion else { finishDismiss(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.generation == token, self.isClosing else { return }
                self.finishDismiss()
            }
        })
    }

    private func finishDismiss() {
        generation += 1
        orderOut(nil)
        editor.didDismiss()
        alphaValue = 1
        ignoresMouseEvents = false
        isClosing = false
    }

    override func keyDown(with event: NSEvent) {
        if !isClosing { super.keyDown(with: event) }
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
                    self.dismiss(animated: true)
                    return nil
                }
            } else {
                if event.window === self { self.editor.mouseDown(at: event.locationInWindow) }
                self.dismissIfOutside()
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.dismissIfOutside()
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.dismiss(animated: true) }
    }

    private func dismissIfOutside() {
        let point = NSEvent.mouseLocation
        // Let the status button's own action toggle the panel, without reopening it.
        if !frame.contains(point), !anchorRect.contains(point) { dismiss(animated: true) }
    }

    private func removeDismissalMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        localMonitor = nil; globalMonitor = nil; activationObserver = nil
    }

    deinit { removeDismissalMonitors() }
}
