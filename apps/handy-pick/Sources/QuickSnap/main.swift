import AppKit
import ApplicationServices
import QuickSnapCore
import OSLog

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: NSStatusItem!
    private let panel = ShortcutPopover()
    private lazy var shortcutPanel = ShortcutPanel(editor: panel)
    private let trigger = ShortcutTrigger()
    private var windowMouseMonitor: Any?
    private var windowClicks = ClickRecognizer(interval: NSEvent.doubleClickInterval)
    private var middleDown: NSEvent?
    private let capture = CaptureController()
    private let shortcutFeedback = ShortcutFeedback()
    private let clipboard = ClipboardMonitor()
    private let historyPreview = HistoryPreview()
    private let desktopPins = DesktopPins()
    private let imageIndex = ImageTextIndex()
    private var routingTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var captureTimeout: Task<Void, Never>?
    private var captureGeneration = 0
    private var permissionTimer: Timer?
    private var lastPermissionsReady = false
    private var didRequestAccessibility = false
    private let peek = HistoryPeek()
    private var preferences: PreferencesModel!
    private var preferencesWindow: PreferencesWindow!
    private var historyTarget: pid_t?
    private var message = ""
    private let gestureLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "QuickSnap", category: "gesture")

    private var monitoringWanted: Bool {
        get { UserDefaults.standard.object(forKey: "monitoringEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "monitoringEnabled") }
    }
    private var permissionsReady: Bool { AXIsProcessTrusted() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            let (profile, reassigned) = try ShortcutProfile.load()
            preferences = PreferencesModel(clipboard: clipboard, profile: profile)
            if !reassigned.isEmpty {
                let updates = reassigned.map { L10n.format("keys.reassigned", $0.title, profile[$0].binding.displayName) }
                shortcutFeedback.showHint(updates.joined(separator: " · "))
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = L10n.text("status.loadShortcuts")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        preferencesWindow = PreferencesWindow(model: preferences)
        preferencesWindow.onFocusChange = { [weak self] in self?.updateSuspension() }
        preferences.onAccess = { [weak self] in self?.requestAccessibilityPermission() }
        preferences.onScreen = { [weak self] in self?.requestScreenCapturePermission() }
        preferences.onGeneralChange = { [weak self] in self?.applyPreferences() }
        preferences.onLanguageChange = { [weak self] in
            guard let self else { return }
            self.preferencesWindow.refreshLanguage()
            self.status.button?.setAccessibilityLabel(AppIdentity.displayName)
            self.shortcutPanel.title = AppIdentity.displayName
            self.panel.refreshLanguage()
            self.desktopPins.refreshLanguage()
            self.showMonitoringStatus()
        }
        preferences.onShortcutChange = { [weak self] in
            self?.applyPreferences()
            self?.startMonitoring()
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = MenuBarIcon.make()
        status.button?.setAccessibilityLabel(AppIdentity.displayName)
        status.button?.target = self; status.button?.action = #selector(statusClicked)
        status.button?.sendAction(on: [.leftMouseUp])
        shortcutPanel.onVisibilityChange = { [weak self] in self?.updateSuspension() }
        panel.onOpenPreferences = { [weak self] in self?.openPreferences() }
        panel.onToggleRecording = { [weak self] in
            guard let self else { return }
            self.preferences.setPaused(!self.preferences.paused)
        }
        panel.makeMoreMenu = { [weak self] in self?.makeMoreMenu() }
        panel.onPeek = { [weak self] entry, row in
            guard let self else { return }
            self.imageIndex.prioritize(entry.id)
            self.peek.show(entry, at: row, nextTo: self.shortcutPanel)
        }
        panel.onHidePeek = { [weak self] animated in self?.peek.hide(animated: animated) }
        panel.onFavorite = { [weak self] in self?.preferences.toggleFavorite($0) }
        panel.onPin = { [weak self] in self?.preferences.togglePin($0) }
        panel.onSizeChange = { [weak self] size in self?.shortcutPanel.resize(to: size) }
        panel.imageIndex = imageIndex
        historyPreview.imageIndex = imageIndex
        preferences.onRetryImages = { [weak self] in
            self?.preferences.feedback(L10n.text("labs.queued"))
            self?.imageIndex.retryFailures()
        }
        imageIndex.onChange = { [weak self] completedID in
            guard let self else { return }
            self.preferences.updateImageSearch(self.imageIndex)
            self.panel.imageIndexDidChange(completed: completedID)
        }
        imageIndex.onError = { [weak self] in self?.preferences.feedback($0, error: true) }
        clipboard.onChange = { [weak self] entries in
            guard let self else { return }
            self.preferences.updateHistory(entries)
            self.imageIndex.update(entries, enabled: self.preferences.imageSearchEnabled)
            self.panel.updateHistory(entries)
            let ids = Set(entries.map(\.id))
            self.historyPreview.retainOnly(ids)
            self.desktopPins.retainOnly(ids)
        }
        clipboard.onUndoAvailability = { [weak self] available in
            self?.preferences.canUndoClear = available
            self?.panel.canUndoClear = available
        }
        desktopPins.onFocusChange = { [weak self] in self?.updateSuspension() }
        desktopPins.onCopy = { [weak self] image in
            self?.copyImage(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
        }
        historyPreview.onDismiss = { [weak self] in
            guard let self else { return }
            self.updateSuspension()
        }
        historyPreview.onFocusChange = { [weak self] in self?.updateSuspension() }
        historyPreview.onEditedImage = { [weak self] image in
            guard let self else { return }
            self.copyImage(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
            self.inform(L10n.text("status.edited"))
        }
        historyPreview.resolve = { [weak self] id in
            self?.clipboard.history.entries.first { $0.id == id }
        }
        historyPreview.onSelect = { [weak self] id, inverse in self?.selectHistory(id, inverse: inverse) }
        panel.onPreview = { [weak self] id in
            guard let self, let entry = self.historyPreview.resolve?(id) else { return }
            let position = self.panel.position
            let ids = self.panel.orderedIDs
            let words = self.panel.searchWords
            let screen = self.shortcutPanel.screen
            self.shortcutPanel.dismiss()
            self.historyPreview.onReturnToList = { [weak self] selected in
                guard let self, let button = self.status.button else { return }
                self.shortcutPanel.show(below: button, returningTo: position, selected: selected)
            }
            self.historyPreview.show(entry, orderedIDs: ids, screen: screen, searchWords: words)
            self.updateSuspension()
        }
        panel.onSelect = historyPreview.onSelect
        panel.onRemove = { [weak self] id in
            self?.clipboard.remove(id)
            HistoryThumbnail.clear()
        }
        panel.onClear = { [weak self] in
            guard let self else { return }
            if self.preferences.canUndoClear {
                self.preferences.undoClear()
                return
            }
            let position = self.panel.position
            self.shortcutPanel.dismiss()
            self.preferences.clear(includingProtected: false)
            HistoryThumbnail.clear()
            if self.preferences.canUndoClear, let button = self.status.button {
                self.shortcutPanel.show(below: button, returningTo: position)
            }
        }
        clipboard.onError = { [weak self] message in
            self?.preferences.feedback(message, error: true)
            self?.shortcutFeedback.showHint(message)
        }
        do {
            try clipboard.restore(count: preferences.historyLimit, days: preferences.retentionDays)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = L10n.text("status.loadHistory")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        clipboard.setPaused(preferences.paused)
        clipboard.start()
        applyPreferences()
        trigger.onToggleHistory = { [weak self] in self?.statusClicked() }
        trigger.onAction = { [weak self] invocation, pid in self?.handleShortcut(invocation, target: pid) }
        trigger.onInteraction = { [weak self] in self?.cancelRouting() }
        windowMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.otherMouseDown, .otherMouseUp, .otherMouseDragged, .leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            self?.handleWindowClick(event) == true ? nil : event
        }
        startMonitoring()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcilePermissions() }
        }
        timer.tolerance = 0.2
        permissionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPreferences()
        return true
    }

    @objc private func statusClicked() {
        reconcilePermissions()
        if shortcutPanel.isPresented {
            shortcutPanel.dismiss(animated: true)
            return
        }
        cancelRouting()
        historyPreview.dismiss()
        guard let button = status.button else { return }
        historyTarget = NSWorkspace.shared.frontmostApplication?.processIdentifier
        clipboard.poll()
        shortcutPanel.show(below: button)
    }

    private func applyPreferences() {
        imageIndex.update(clipboard.history.entries, enabled: preferences.imageSearchEnabled)
        if preferences.desktopPinsEnabled {
            panel.onDesktopPin = { [weak self] id in self?.pinHistoryImage(id) }
            historyPreview.onDesktopPin = { [weak self] image, id in self?.desktopPins.show(image, sourceID: id) }
        } else {
            panel.onDesktopPin = nil
            historyPreview.onDesktopPin = nil
            desktopPins.closeAll()
        }
        panel.pasteByDefault = preferences.pasteByDefault
        historyPreview.pasteByDefault = preferences.pasteByDefault
        panel.hoverDelay = preferences.hoverEnabled ? Double(preferences.hoverDelay) / 1000 : nil
        panel.pinBinding = preferences.binding(.pin)
        panel.paused = preferences.paused
        shortcutPanel.toggleBinding = preferences.binding(.panel)
        switch preferences.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
        refresh()
    }

    private func selectHistory(_ id: UUID, inverse: Bool) {
        let paste = preferences.pasteByDefault != inverse
        guard clipboard.select(id) else { shortcutFeedback.showHint(L10n.text("status.noItem")); return }
        let count = NSPasteboard.general.changeCount
        shortcutPanel.dismiss()
        guard paste else { shortcutFeedback.showCopied(); return }
        guard permissionsReady else {
            shortcutFeedback.showHint(L10n.text("status.pasteAccess"))
            return
        }
        guard let pid = historyTarget, pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            shortcutFeedback.showHint(L10n.text("status.pasteTarget"))
            return
        }
        // Give the non-activating panel's field editor time to relinquish focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) { [weak self] in
            guard let self else { return }
            guard !self.shortcutPanel.isPresented, !self.preferencesWindow.isKey,
                  NSPasteboard.general.changeCount == count,
                  self.performShortcut(.paste, target: pid) else {
                self.shortcutFeedback.showHint(L10n.text("status.pasteChanged"))
                return
            }
        }
    }

    private func refresh() {
        status.button?.toolTip = L10n.format("menu.tooltip", AppIdentity.displayName, preferences.binding(.panel).displayName, message)
    }

    private func inform(_ text: String) { message = text; refresh() }
    private func showShortcutHint(_ text: String, outcome: String) {
        recordGestureOutcome(outcome)
        inform(text)
        shortcutFeedback.showHint(text)
    }

    private func recordGestureOutcome(_ outcome: String) {
        gestureLog.notice("\(outcome, privacy: .public)")
        // A single local status code remains available when unified logging is disabled.
        // It contains no input text, image, application identifier or control content.
        UserDefaults.standard.set(outcome, forKey: "lastGestureOutcome")
    }

    private func updateSuspension() {
        resetWindowClicks()
        trigger.suspended = capture.active || captureTask != nil || historyPreview.window?.isKeyWindow == true ||
            desktopPins.isEditing || shortcutPanel.isPresented || preferencesWindow?.isKey == true
    }

    private func resetWindowClicks() {
        middleDown = nil
        windowClicks.cancel()
    }

    private func middleClickSlot(in window: NSWindow) -> KeySlot? {
        let slot: KeySlot
        if capture.textSelection(in: window) != nil {
            slot = .copy
        } else if preferencesWindow.owns(window) || (window === shortcutPanel && shortcutPanel.isPresented),
                  !capture.active, captureTask == nil, !desktopPins.isEditing {
            slot = .capture
        } else { return nil }
        return preferences.profile[slot] == ShortcutSpec(binding: .mouse(2), mode: .doublePress) ? slot : nil
    }

    // Global shortcuts stay suspended while editing settings, searching history
    // or taking a screenshot. Only a completed gesture in one of these windows is
    // handled locally. Returns true to keep a copy click away from the text overlay,
    // so that it cannot disturb the selection it is about to copy.
    private func handleWindowClick(_ event: NSEvent) -> Bool {
        guard event.type == .otherMouseDown || event.type == .otherMouseUp || event.type == .otherMouseDragged,
              event.buttonNumber == 2, let window = event.window,
              NSApp.modalWindow == nil, preferences.recording == nil, !preferences.trying, monitoringWanted,
              let slot = middleClickSlot(in: window) else {
            resetWindowClicks()
            return false
        }
        let consumed = slot == .copy
        if event.type == .otherMouseDown {
            if middleDown != nil { resetWindowClicks() }
            middleDown = event
            return consumed
        }
        guard let down = middleDown, down.windowNumber == event.windowNumber,
              event.timestamp - down.timestamp <= windowClicks.interval,
              hypot(event.locationInWindow.x - down.locationInWindow.x,
                    event.locationInWindow.y - down.locationInWindow.y) <= windowClicks.tolerance else {
            resetWindowClicks()
            return consumed
        }
        guard event.type == .otherMouseUp else { return consumed }
        middleDown = nil
        guard let id = Int32(exactly: window.windowNumber), id > 0,
              windowClicks.press(at: down.timestamp, point: down.locationInWindow, target: id) != nil else { return consumed }
        if slot == .copy {
            capture.textSelection(in: window)?.copyText(allIfUnselected: false)
        } else {
            cancelRouting()
            beginCapture(including: window)
        }
        return consumed
    }

    private func reconcilePermissions() {
        if preferencesWindow.isVisible { preferences.refreshPermissions() }
        guard permissionsReady != lastPermissionsReady else { return }
        startMonitoring()
    }

    private func cancelCapture() {
        captureGeneration &+= 1
        captureTask?.cancel()
        captureTask = nil
        captureTimeout?.cancel()
        captureTimeout = nil
        capture.cancel()
        updateSuspension()
    }

    private func startMonitoring() {
        cancelRouting()
        cancelCapture()
        trigger.stop()
        trigger.profile = preferences.profile
        updateSuspension()
        lastPermissionsReady = permissionsReady
        if lastPermissionsReady && monitoringWanted { trigger.start() }
        showMonitoringStatus()
    }

    private func showMonitoringStatus() {
        guard lastPermissionsReady else { inform(L10n.text("status.needAccess")); return }
        guard monitoringWanted else { inform(L10n.text("status.paused")); return }
        inform(trigger.running ? L10n.text("status.enabled") : L10n.text("status.listenerFailed"))
    }

    @objc private func toggle() {
        guard permissionsReady else { requestAccessibilityPermission(); return }
        monitoringWanted = !trigger.running
        startMonitoring()
    }

    private func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        if permissionsReady {
            add(trigger.running ? L10n.text("menu.pauseKeys") : L10n.text("menu.enableKeys"), #selector(toggle), to: menu)
        } else {
            add(L10n.text("menu.accessibility"), #selector(requestAccessibilityPermission), to: menu)
        }
        if !CGPreflightScreenCaptureAccess() {
            add(L10n.text("menu.screen"), #selector(requestScreenCapturePermission), to: menu)
        }
        if !desktopPins.isEmpty {
            menu.addItem(.separator())
            add(desktopPins.isHidden ? L10n.text("menu.showPins") : L10n.text("menu.hidePins"), #selector(togglePins), to: menu)
            if desktopPins.hasClickThrough {
                add(L10n.text("menu.restorePins"), #selector(restorePins), to: menu)
            }
            add(L10n.text("menu.closePins"), #selector(closePins), to: menu)
        }
        menu.addItem(.separator()); add(L10n.format("menu.quit", AppIdentity.displayName), #selector(quit), to: menu)
        return menu
    }
    @discardableResult private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item); return item
    }
    @objc private func openPreferences() {
        shortcutPanel.dismiss()
        historyPreview.dismiss()
        preferencesWindow.present()
    }

    private func pinHistoryImage(_ id: UUID) {
        guard preferences.desktopPinsEnabled, let entry = historyPreview.resolve?(id),
              case .image(let data, _) = entry.content,
              let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            shortcutFeedback.showHint(L10n.text("status.openImage"))
            return
        }
        shortcutPanel.dismiss()
        desktopPins.show(image, sourceID: id)
    }

    @objc private func togglePins() { shortcutPanel.dismiss(); desktopPins.toggleHidden() }
    @objc private func restorePins() { shortcutPanel.dismiss(); desktopPins.restoreInteraction() }
    @objc private func closePins() { shortcutPanel.dismiss(); desktopPins.closeAll() }

    private func beginCapture(delay: Duration = .zero, including window: NSWindow? = nil) {
        guard !capture.active, captureTask == nil else { return }
        guard CGPreflightScreenCaptureAccess() else {
            shortcutPanel.dismiss()
            showShortcutHint(L10n.text("status.screen"), outcome: "capture-permission-required")
            return
        }
        recordGestureOutcome("capture-shortcut-started")
        shortcutFeedback.hide()
        // Keep a deliberately targeted history panel on screen until the snapshot is taken.
        let keepPanel = window === shortcutPanel
        let windowID = window.flatMap { CGWindowID(exactly: $0.windowNumber) }
        if !keepPanel { shortcutPanel.dismiss() }
        captureGeneration &+= 1
        let generation = captureGeneration
        captureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == captureGeneration {
                    captureTask = nil
                    captureTimeout?.cancel()
                    captureTimeout = nil
                    updateSuspension()
                }
            }
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                let frames = try await capture.captureScreens(including: windowID)
                try Task.checkCancellation()
                guard generation == captureGeneration else { return }
                if keepPanel { shortcutPanel.dismiss() }
                capture.show(frames, allowPin: preferences.desktopPinsEnabled) { [weak self] outcome in
                    guard let self, generation == self.captureGeneration else { return }
                    self.updateSuspension()
                    switch outcome {
                    case .cancelled:
                        self.inform(L10n.text("status.cancelled"))
                    case .pin(let image):
                        self.desktopPins.show(image)
                        self.inform(L10n.text("status.pinned"))
                    case .copy(let image):
                        self.copyImage(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
                        self.inform(L10n.text("status.screenshot"))
                        NSSound(named: "Pop")?.play()
                    }
                }
                recordGestureOutcome("capture-overlay-shown")
            } catch {
                guard generation == captureGeneration, !Task.isCancelled else { return }
                showShortcutHint(L10n.text("status.captureFailed"), outcome: "capture-failed")
                gestureLog.error("ScreenCaptureKit error \((error as NSError).code, privacy: .public)")
            }
        }
        captureTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, generation == captureGeneration, captureTask != nil else { return }
            cancelCapture()
            showShortcutHint(L10n.text("status.timeout"), outcome: "capture-timed-out")
        }
        updateSuspension()
    }
    private func handleShortcut(_ invocation: ShortcutTrigger.Invocation, target pid: pid_t) {
        guard trigger.running, !capture.active, captureTask == nil, pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        cancelRouting()
        shortcutFeedback.hide()
        shortcutPanel.dismiss()
        switch invocation {
        case .direct(let action):
            performShortcut(action, target: pid)
        case .shared(let actions, let point):
            routeSharedShortcut(actions, target: pid, at: point)
        }
    }

    private func routeSharedShortcut(_ actions: Set<ShortcutAction>, target pid: pid_t, at point: CGPoint) {
        routingTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { routingTask = nil } }
            let action = await InputTarget.resolve(at: point, foregroundPID: pid, actions: actions)
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            switch action {
            case .copy(let text):
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(text, forType: .string) {
                    clipboard.poll()
                    recordGestureOutcome("selected-text-copied")
                    inform(L10n.text("status.selection"))
                    shortcutFeedback.showCopied()
                } else {
                    finishSharedShortcut(actions, target: pid, hint: L10n.text("status.copyFailed"), outcome: "copy-write-failed")
                }
            case .copyFocused(let input):
                if !(await input.isFocused()) || Task.isCancelled || !performShortcut(.copy, target: pid) {
                    finishSharedShortcut(actions, target: pid, hint: L10n.text("status.copyFocus"),
                                         outcome: "copy-focus-unconfirmed")
                }
            case .unknownSelection:
                finishSharedShortcut(actions, target: pid, hint: L10n.text("status.unknownSelection"),
                                     outcome: "shared-shortcut-selection-unknown")
            case .paste(let input):
                guard !(NSPasteboard.general.types?.isEmpty ?? true) else {
                    finishSharedShortcut(actions, target: pid, hint: L10n.text("status.empty"), outcome: "paste-clipboard-empty")
                    return
                }
                let readiness = await input.prepareForPaste()
                guard !Task.isCancelled else { return }
                if readiness == .unsafeSelection {
                    finishSharedShortcut(actions, target: pid, hint: L10n.text("status.unknownSelection"),
                                         outcome: "shared-shortcut-selection-changed")
                } else if readiness != .ready || !performShortcut(.paste, target: pid) {
                    finishSharedShortcut(actions, target: pid, hint: L10n.text("status.pasteFocus"),
                                         outcome: "paste-focus-unconfirmed")
                }
            case .unavailable:
                finishSharedShortcut(actions, target: pid, hint: L10n.text("status.unsupported"),
                                     outcome: "shared-shortcut-no-match")
            }
        }
    }

    private func finishSharedShortcut(_ actions: Set<ShortcutAction>, target pid: pid_t,
                                      hint: String, outcome: String) {
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        if actions.contains(.capture) {
            performShortcut(.capture, target: pid)
        } else {
            showShortcutHint(hint, outcome: outcome)
        }
    }

    private func cancelRouting() {
        guard let routingTask else { return }
        routingTask.cancel()
        self.routingTask = nil
    }

    @discardableResult private func performShortcut(_ action: ShortcutAction, target pid: pid_t) -> Bool {
        switch action {
        case .copy:
            guard postShortcut(key: 8, to: pid) else { return false } // C
            recordGestureOutcome("copy-shortcut-posted")
            inform(L10n.text("status.sentCopy"))
        case .paste:
            guard postShortcut(key: 9, to: pid) else { return false } // V
            recordGestureOutcome("paste-shortcut-posted")
            inform(L10n.text("status.sentPaste"))
        case .capture:
            beginCapture()
        }
        return true
    }

    private func copyImage(_ image: NSImage) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            shortcutFeedback.showHint(L10n.text("status.convertImage"))
            return
        }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setData(png, forType: .png) else { inform(L10n.text("status.copyFailed")); return }
        if let tiff = image.tiffRepresentation { NSPasteboard.general.setData(tiff, forType: .tiff) }
        clipboard.poll(source: AppIdentity.displayName)
        shortcutFeedback.showCopied()
    }
    private func postShortcut(key: CGKeyCode, to pid: pid_t) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard AXIsProcessTrusted(),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: ShortcutTrigger.syntheticEventTag)
            event.postToPid(pid)
        }
        return true
    }

    @objc private func requestAccessibilityPermission() {
        shortcutPanel.dismiss()
        guard !permissionsReady else { reconcilePermissions(); return }
        if !didRequestAccessibility {
            didRequestAccessibility = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        openSettings("Privacy_Accessibility")
    }
    @objc private func requestScreenCapturePermission() {
        shortcutPanel.dismiss()
        guard !CGPreflightScreenCaptureAccess() else { return }
        inform(L10n.text("status.needScreen"))
        _ = CGRequestScreenCaptureAccess()
        openSettings("Privacy_ScreenCapture")
    }

    private func openSettings(_ section: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(section)") { NSWorkspace.shared.open(url) }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        if let windowMouseMonitor { NSEvent.removeMonitor(windowMouseMonitor) }
        cancelRouting()
        cancelCapture()
        trigger.stop()
        historyPreview.dismiss()
        desktopPins.closeAll()
        imageIndex.update([], enabled: false)
        clipboard.stop()
    }
}

HistoryOCR.runWorkerIfRequested()

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
