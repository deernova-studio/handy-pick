import SwiftUI

@MainActor final class PreferencesWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let model: PreferencesModel
    private var monitor: Any?
    var onFocusChange: (() -> Void)?
    var isKey: Bool { window.isKeyWindow }
    var isVisible: Bool { window.isVisible }

    init(model: PreferencesModel) {
        self.model = model
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 608, height: 508),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "\(AppIdentity.displayName) · 偏好设置"
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: PreferencesView(model: model))
        window.contentViewController = host
        window.setContentSize(NSSize(width: 608, height: 508))
        window.contentMinSize = NSSize(width: 540, height: 400)
        window.delegate = self
        window.center()
        model.onFinish = { [weak self] in self?.window.close() }
    }

    func present() {
        model.refreshPermissions()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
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
