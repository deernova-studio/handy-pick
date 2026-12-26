import AppKit
import ScreenCaptureKit
import QuickSnapCore

struct ScreenFrame {
    let screen: NSScreen
    let image: CGImage
}

enum CaptureFailure: LocalizedError {
    case noDisplay, invalidSelection
    var errorDescription: String? {
        switch self {
        case .noDisplay: return L10n.text("capture.display")
        case .invalidSelection: return L10n.text("capture.selection")
        }
    }
}

@MainActor final class CaptureController {
    enum Outcome {
        case copy(CGImage)
        case pin(CGImage)
        case cancelled
    }

    private var panels: [SelectionPanel] = []
    private var completion: ((Outcome) -> Void)?
    var active: Bool { !panels.isEmpty }

    func textSelection(in window: NSWindow) -> ImageTextSelection? {
        guard let panel = panels.first(where: { $0 === window }) else { return nil }
        return (panel.contentView as? SelectionView)?.textSelection
    }

    func captureScreens(including windowID: CGWindowID? = nil) async throws -> [ScreenFrame] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let included = content.windows.filter { $0.windowID == windowID }
        var result: [ScreenFrame] = []
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: included)
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * screen.backingScaleFactor)
            config.height = Int(screen.frame.height * screen.backingScaleFactor)
            config.showsCursor = false
            config.captureResolution = .best
            config.ignoreShadowsDisplay = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            result.append(ScreenFrame(screen: screen, image: image))
        }
        guard !result.isEmpty else { throw CaptureFailure.noDisplay }
        return result
    }

    func show(_ frames: [ScreenFrame], allowPin: Bool, completion: @escaping (Outcome) -> Void) {
        cancel()
        self.completion = completion
        for frame in frames {
            let panel = SelectionPanel(contentRect: frame.screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.setFrame(frame.screen.frame, display: false)
            panel.isOpaque = true
            panel.backgroundColor = .black
            panel.hasShadow = false
            let view = SelectionView(image: frame.image)
            view.onComplete = { [weak self] image in self?.finish(image.map(Outcome.copy) ?? .cancelled) }
            if allowPin {
                view.onDesktopPin = { [weak self] image in self?.finish(.pin(image)) }
            }
            panel.contentView = view
            panels.append(panel)
            panel.displayIfNeeded()
        }
        // Prepare every display before showing any overlay; never animate or constrain it to the work area.
        panels.forEach { $0.orderFrontRegardless() }
        let mouse = NSEvent.mouseLocation
        if let panel = panels.first(where: { $0.frame.contains(mouse) }) ?? panels.first {
            panel.makeKey(); panel.makeFirstResponder(panel.contentView)
        }
        NSCursor.crosshair.push()
    }

    func cancel() { if active { finish(.cancelled) } }
    private func finish(_ outcome: Outcome) {
        let callback = completion
        completion = nil
        // Leaving the window also stops text recognition and hides its copy feedback.
        for panel in panels { panel.orderOut(nil); panel.close(); panel.contentView = nil }
        panels.removeAll()
        NSCursor.pop()
        callback?(outcome)
    }

}

final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
