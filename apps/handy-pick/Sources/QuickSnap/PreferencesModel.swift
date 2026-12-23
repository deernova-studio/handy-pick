import AppKit
import ApplicationServices
import Combine
import QuickSnapCore

@MainActor final class PreferencesModel: ObservableObject {
    private let clipboard: ClipboardMonitor
    private let defaults = UserDefaults.standard
    @Published var pane = PreferencesView.Pane.general
    var onGeneralChange: (() -> Void)?
    var onLanguageChange: (() -> Void)?
    var onShortcutChange: (() -> Void)?
    var onAccess: (() -> Void)?
    var onScreen: (() -> Void)?
    var onFinish: (() -> Void)?

    @Published var language = AppLanguage.selected {
        didSet {
            guard oldValue != language else { return }
            AppLanguage.selected = language
            clearFeedback()
            onLanguageChange?()
        }
    }
    @Published var pasteByDefault: Bool { didSet { save(pasteByDefault, "pasteByDefault") } }
    @Published var hoverEnabled: Bool { didSet { save(hoverEnabled, "hoverEnabled") } }
    @Published var hoverDelay: Int { didSet { save(hoverDelay, "hoverDelay") } }
    @Published var appearance: String { didSet { save(appearance, "appearance") } }
    @Published var desktopPinsEnabled: Bool { didSet { save(desktopPinsEnabled, "desktopPinsEnabled") } }
    @Published var imageSearchEnabled: Bool { didSet { save(imageSearchEnabled, "imageSearchEnabled") } }
    @Published private(set) var imagesRemaining = 0
    @Published private(set) var imageFailures = 0
    var onRetryImages: (() -> Void)?
    @Published private(set) var accessibility = false
    @Published private(set) var screenRecording = false
    @Published private(set) var storesLocally = false
    @Published private(set) var historyLimit: Int
    @Published private(set) var retentionDays: Int
    @Published private(set) var count = 0
    @Published private(set) var protectedCount = 0
    @Published var canUndoClear = false
    @Published private(set) var paused: Bool
    @Published private(set) var profile: ShortcutProfile
    @Published private(set) var message = ""
    @Published private(set) var isError = false
    @Published private(set) var recording: KeySlot?
    @Published private(set) var trying = false
    var shared: Bool { profile.shared }
    private var modifierCandidate: UInt16?
    private var lastTest: (ShortcutBinding, TimeInterval)?

    init(clipboard: ClipboardMonitor, profile: ShortcutProfile) {
        self.clipboard = clipboard
        self.profile = profile
        defaults.register(defaults: ["hoverEnabled": true, "hoverDelay": 350, "appearance": "system",
                                     "historyLimit": 60, "retentionDays": 0])
        pasteByDefault = defaults.bool(forKey: "pasteByDefault")
        hoverEnabled = defaults.bool(forKey: "hoverEnabled")
        hoverDelay = defaults.integer(forKey: "hoverDelay")
        appearance = defaults.string(forKey: "appearance") ?? "system"
        desktopPinsEnabled = defaults.bool(forKey: "desktopPinsEnabled")
        imageSearchEnabled = defaults.bool(forKey: "imageSearchEnabled")
        paused = defaults.bool(forKey: "historyPaused")
        historyLimit = defaults.integer(forKey: "historyLimit")
        retentionDays = defaults.integer(forKey: "retentionDays")
    }

    private func save(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        clearFeedback()
        onGeneralChange?()
    }

    func clearFeedback() { feedback("") }

    func feedback(_ text: String, error: Bool = false) {
        message = text
        isError = error
    }

    func refreshPermissions() {
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        if accessibility != ax { accessibility = ax }
        if screenRecording != screen { screenRecording = screen }
    }

    func requestAccess() { stopListening(); onAccess?() }
    func requestScreen() { stopListening(); onScreen?() }
    func finish() { stopListening(); onFinish?() }

    func updateHistory(_ entries: [ClipboardHistory.Entry]) {
        storesLocally = clipboard.storesLocally
        count = entries.count
        protectedCount = entries.filter(\.isProtected).count
    }

    func updateImageSearch(_ index: ImageTextIndex) {
        imagesRemaining = index.remaining
        imageFailures = index.failedCount
    }

    private func confirm(_ title: String, _ detail: String, _ action: String, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: L10n.text("action.cancel"))
        alert.addButton(withTitle: action).hasDestructiveAction = destructive
        let accepted = alert.runModal() == .alertSecondButtonReturn
        if !accepted { clearFeedback() }
        return accepted
    }

    func setLocal(_ on: Bool) {
        guard on != storesLocally else { return }
        let accepted = on
            ? confirm(L10n.text("privacy.confirmLocal"), L10n.format("privacy.localDetail", L10n.items(count)), L10n.text("privacy.local"))
            : confirm(L10n.text("privacy.confirmMemory"), L10n.text("privacy.memoryDetail"), L10n.text("privacy.removeFile"), destructive: true)
        guard accepted else { return }
        do {
            try clipboard.setLocal(on)
            storesLocally = clipboard.storesLocally
            clearFeedback()
        } catch {
            feedback(L10n.format("privacy.storageError", error.localizedDescription), error: true)
        }
    }

    func setLimit(_ n: Int) { applyLimits(n, retentionDays) }
    func setDays(_ n: Int) { applyLimits(historyLimit, n) }
    private func applyLimits(_ limit: Int, _ days: Int) {
        var proposed = clipboard.history
        proposed.setLimits(count: limit, days: days)
        let delta = count - proposed.entries.count
        if delta > 0 && !confirm(L10n.text("privacy.confirmLimits"), L10n.format("privacy.limitDetail", L10n.items(delta)),
                                  L10n.text("privacy.apply"), destructive: true) { return }
        historyLimit = limit
        retentionDays = days
        defaults.set(limit, forKey: "historyLimit")
        defaults.set(days, forKey: "retentionDays")
        clipboard.setLimits(count: limit, days: days)
        clearFeedback()
    }

    func toggleFavorite(_ id: UUID) {
        var proposed = clipboard.history
        proposed.toggleFavorite(id)
        if proposed.entries.count < count && !confirm(L10n.text("privacy.confirmUnfavorite"),
            L10n.text("privacy.unprotectDetail"), L10n.text("action.unfavorite"), destructive: true) { return }
        clipboard.toggleFavorite(id)
    }

    func togglePin(_ id: UUID) {
        var proposed = clipboard.history
        proposed.togglePin(id)
        if proposed.entries.count < count && !confirm(L10n.text("privacy.confirmUnpin"),
            L10n.text("privacy.unprotectDetail"), L10n.text("action.unpin"), destructive: true) { return }
        clipboard.togglePin(id)
    }

    func undoClear() { clipboard.undoClear() }

    func clear(includingProtected: Bool) {
        let n = includingProtected ? count : count - protectedCount
        let title = includingProtected ? L10n.text("privacy.deleteAll") : L10n.text("privacy.deleteRegular")
        let detail = includingProtected ? "privacy.deleteDetail" : "privacy.deleteRegularDetail"
        guard n > 0, confirm(L10n.format("privacy.confirmDelete", title), L10n.format(detail, L10n.items(n)),
                             title, destructive: true) else { return }
        clipboard.clear(includingProtected: includingProtected)
        clearFeedback()
    }

    func setPaused(_ on: Bool) {
        clipboard.setPaused(on)
        paused = on
        save(on, "historyPaused")
    }

    func binding(_ slot: KeySlot) -> ShortcutBinding { profile[slot].binding }

    func triggerStyle(_ slot: KeySlot) -> String {
        if binding(slot) == .mouse(2) { return "middle" }
        return profile[slot].mode == .chord ? "once" : "twice"
    }

    func setTriggerStyle(_ value: String, for slot: KeySlot) {
        guard slot.action != nil else { return }
        stopListening()
        let mode: ShortcutMode = value == "once" ? .chord : .doublePress
        var key = binding(slot)
        if value == "middle" { key = .mouse(2) }
        else if key == .mouse(2) || !mode.accepts(key) {
            // Do not assign an arbitrary keyboard shortcut when leaving mouse mode.
            record(slot)
            newKeyMode = mode
            feedback(L10n.format(mode == .chord ? "keys.recordOnce" : "keys.recordTwice", slot.title))
            return
        }
        setKey(key, for: slot, mode: mode)
    }

    func setShared(_ on: Bool) {
        stopListening()
        var next = profile
        next.setShared(on)
        apply(next)
    }

    func restoreShortcuts() {
        stopListening()
        if confirm(L10n.text("keys.confirmRestore"), L10n.text("keys.confirmDetail"), L10n.text("keys.confirm")) {
            apply(ShortcutProfile())
        }
    }

    private func apply(_ next: ShortcutProfile) {
        do {
            try next.save()
            profile = next
            stopListening()
            clearFeedback()
            onShortcutChange?()
        } catch { feedback(L10n.format("keys.saveFailed", error.localizedDescription), error: true) }
    }

    private var newKeyMode: ShortcutMode?
    private func setKey(_ binding: ShortcutBinding, for slot: KeySlot, mode: ShortcutMode) {
        var next = profile
        next[slot] = ShortcutSpec(binding: binding, mode: mode)
        if let problem = next.problem(for: slot) { feedback(problem, error: true); return }
        apply(next)
    }

    func record(_ slot: KeySlot) {
        if recording == slot { stopListening(); return }
        stopListening()
        recording = slot
        feedback(L10n.text("keys.recordPrompt"))
    }

    func toggleTrial() {
        let start = !trying
        stopListening()
        trying = start
        if start { feedback(L10n.text("keys.tryPrompt")) }
    }

    func stopListening() {
        if recording != nil || trying { clearFeedback() }
        trying = false
        recording = nil
        lastTest = nil
        modifierCandidate = nil
        newKeyMode = nil
    }

    // Called only by the preferences window's local event monitor.
    func handle(_ event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 53 {
            if trying || recording != nil { stopListening() } else { finish() }
            return true
        }
        guard recording != nil || trying else { return false }
        let value: ShortcutBinding
        switch event.type {
        case .keyDown:
            guard !event.isARepeat else { return true }
            modifierCandidate = nil
            value = .key(event.keyCode, UInt64(event.modifierFlags.rawValue) & ShortcutBinding.modifierMask)
        case .flagsChanged:
            guard ShortcutBinding.isModifier(event.keyCode) else { return false }
            if modifierCandidate == event.keyCode {
                modifierCandidate = nil
                value = .modifier(event.keyCode)
            } else { modifierCandidate = event.keyCode; return false }
        case .otherMouseDown:
            modifierCandidate = nil
            value = .mouse(Int64(event.buttonNumber))
        default: modifierCandidate = nil; return false
        }
        if trying {
            test(value, at: event.timestamp)
        } else if let slot = recording {
            var mode = newKeyMode ?? profile[slot].mode
            if case .mouse = value, slot.action != nil { mode = .doublePress }
            setKey(value, for: slot, mode: mode)
        }
        return event.type != .flagsChanged
    }

    private func test(_ key: ShortcutBinding, at time: TimeInterval) {
        let matches = profile.matchingSlots(for: key)
        guard let first = matches.first else { lastTest = nil; feedback(L10n.text("keys.unassigned")); return }
        if profile[first].mode == .doublePress {
            guard let (previous, start) = lastTest, key == previous, time - start <= NSEvent.doubleClickInterval else {
                lastTest = (key, time)
                feedback(L10n.text("keys.pressAgain"))
                return
            }
        }
        lastTest = nil
        feedback(L10n.format("keys.matched", matches.map(\.title).joined(separator: L10n.text("keys.separator"))))
    }
}
