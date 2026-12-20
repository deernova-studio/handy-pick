import SwiftUI

@MainActor final class PreferencesWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let model: PreferencesModel
    private var monitor: Any?
    private var previousApplication: NSRunningApplication?
    var onFocusChange: (() -> Void)?
    var isKey: Bool { window.isKeyWindow }
    var isVisible: Bool { window.isVisible }
    func owns(_ candidate: NSWindow) -> Bool { candidate === window }

    init(model: PreferencesModel) {
        self.model = model
        let size = NSSize(width: 560, height: PreferencesView.generalHeight)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        refreshLanguage()
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: PreferencesView(model: model) { [weak self] height in
            // Let the hosting view finish layout before changing the window frame.
            DispatchQueue.main.async { [weak self] in self?.resize(to: height) }
        })
        // The pane controls the height. A new feedback label must not resize the window.
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(size)
        window.contentMinSize = NSSize(width: 540, height: PreferencesView.labsHeight)
        window.contentMaxSize = NSSize(width: Deernova.formMax, height: 560)
        window.delegate = self
        window.center()
        rememberFrontmostApplication(nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(rememberFrontmostApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        model.onFinish = { [weak self] in self?.window.close() }
    }

    func refreshLanguage() {
        window.title = L10n.text("settings.title")
    }

    private func resize(to height: CGFloat) {
        guard !window.inLiveResize else { return }
        var frame = window.frame
        let delta = height - window.contentRect(forFrameRect: frame).height
        frame.origin.y -= delta
        frame.size.height += delta
        if let screen = window.screen {
            frame.origin.y = max(frame.origin.y, screen.visibleFrame.minY)
            frame = window.constrainFrameRect(frame, to: screen)
        }
        if window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Deernova.durationBase
                window.animator().setFrame(frame, display: true)
            }
        } else {
            window.setFrame(frame, display: true)
        }
    }

    func present() {
        model.refreshPermissions()
        rememberFrontmostApplication(nil)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    // An accessory app can remain frontmost even after its last window closes.
    // Track app switches while Settings is open, too.
    @objc private func rememberFrontmostApplication(_ notification: Notification?) {
        let activated = notification?.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let app = activated ?? NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousApplication = app
    }

    func windowWillClose(_ notification: Notification) {
        guard NSApp.isActive, NSApp.keyWindow == nil || window.isKeyWindow else { return }
        if let app = previousApplication, !app.isTerminated, !app.isHidden {
            NSApp.yieldActivation(to: app)
            if app.activate(options: []) { return }
        }
        NSApp.deactivate()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onFocusChange?()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .otherMouseDown, .leftMouseDown]) {
            [weak self] event in
            guard let self, self.window.isKeyWindow, event.window === self.window else { return event }
            return self.model.handle(event) ? nil : event
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        model.stopListening()
        onFocusChange?()
    }
}
