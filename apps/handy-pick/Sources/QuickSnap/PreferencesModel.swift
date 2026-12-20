import AppKit
import ApplicationServices
import Combine
import QuickSnapCore

@MainActor final class PreferencesModel: ObservableObject {
    private let clipboard: ClipboardMonitor
    private let defaults = UserDefaults.standard
    @Published var pane = PreferencesView.Pane.general
    var onGeneralChange: (() -> Void)?
    var onShortcutChange: (() -> Void)?
    var onAccess: (() -> Void)?
    var onScreen: (() -> Void)?
    var onFinish: (() -> Void)?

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
    @Published private(set) var pinnedCount = 0
    @Published private(set) var paused: Bool
    @Published private(set) var profile: ShortcutProfile
    @Published private(set) var message = "设置自动保存"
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
        feedback("已保存")
        onGeneralChange?()
    }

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
        pinnedCount = entries.filter(\.pinned).count
    }

    func updateImageSearch(_ index: ImageTextIndex) {
        imagesRemaining = index.remaining
        imageFailures = index.failedCount
    }

    private func confirm(_ title: String, _ detail: String, _ action: String, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: action).hasDestructiveAction = destructive
        let accepted = alert.runModal() == .alertSecondButtonReturn
        if !accepted { feedback("已取消，原设置保持不变") }
        return accepted
    }

    func setLocal(_ on: Bool) {
        guard on != storesLocally else { return }
        let accepted = on
            ? confirm("在本机保存历史？", "当前 \(count) 条记录、固定项和后续复制的图文将以未加密文件保存在当前账户的应用支持目录。请留意敏感内容。", "保存到本机")
            : confirm("切换为仅内存？", "将移除随取保存的本机历史文件。当前列表保留到退出，包括固定项。", "移除副本并切换", destructive: true)
        guard accepted else { return }
        do {
            try clipboard.setLocal(on)
            storesLocally = clipboard.storesLocally
            feedback(on ? "本机历史已启用" : "本机历史文件已移除，退出后清空记录")
        } catch {
            feedback("保存方式未更改：\(error.localizedDescription)", error: true)
        }
    }

    func setLimit(_ n: Int) { applyLimits(n, retentionDays) }
    func setDays(_ n: Int) { applyLimits(historyLimit, n) }
    private func applyLimits(_ limit: Int, _ days: Int) {
        var proposed = clipboard.history
        proposed.setLimits(count: limit, days: days)
        let delta = count - proposed.entries.count
        if delta > 0 && !confirm("应用新的保留规则？", "将移除 \(delta) 条过期或超出上限的记录。固定内容不受影响。",
                                  "移除并应用", destructive: true) { return }
        historyLimit = limit
        retentionDays = days
        defaults.set(limit, forKey: "historyLimit")
        defaults.set(days, forKey: "retentionDays")
        clipboard.setLimits(count: limit, days: days)
        feedback("保留规则已更新")
    }

    func togglePin(_ id: UUID) {
        var proposed = clipboard.history
        proposed.togglePin(id)
        if proposed.entries.count < count && !confirm("取消固定并应用保留规则？",
            "受当前时长或条数限制，一条未固定的记录将被移除。", "取消固定", destructive: true) { return }
        clipboard.togglePin(id)
    }

    func clear(includingPinned: Bool) {
        let n = includingPinned ? count : count - pinnedCount
        let title = includingPinned ? "清空全部历史" : "清空未固定的记录"
        guard n > 0, confirm(title + "？", "将移除 \(n) 条记录。系统剪贴板中的当前内容保持不变。",
                             title, destructive: true) else { return }
        clipboard.clear(includingPinned: includingPinned)
        feedback("已清空 \(n) 条记录")
    }

    func setPaused(_ on: Bool) {
        clipboard.setPaused(on)
        paused = on
        save(on, "historyPaused")
        feedback(on ? "已暂停记录，已有历史仍可使用" : "已继续记录")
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
            feedback("请为「\(slot.title)」录制\(mode == .chord ? "单次" : "连按两次")键。Esc 取消")
            return
        }
        setKey(key, for: slot, mode: mode)
    }

    func setShared(_ on: Bool) {
        stopListening()
        var next = profile
        next.shared = on
        if !on {
            for slot in [KeySlot.paste, .capture] {
                if let why = next.problem(for: slot) { feedback(why + "，请先修改复制键", error: true); return }
            }
        }
        apply(next)
    }

    func restoreShortcuts() {
        stopListening()
        if confirm("恢复默认快捷键？", "将替换当前各项绑定并关闭共用。", "恢复默认") {
            apply(ShortcutProfile())
        }
    }

    private func apply(_ next: ShortcutProfile) {
        do {
            try next.save()
            profile = next
            stopListening()
            feedback("快捷键已保存")
            onShortcutChange?()
        } catch { feedback("未保存快捷键：\(error.localizedDescription)", error: true) }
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
        feedback("请按下新的快捷键，Esc 取消")
    }

    func toggleTrial() {
        let start = !trying
        stopListening()
        trying = start
        if start { feedback("请在此窗口内试按，Esc 退出") }
    }

    func stopListening() {
        if recording != nil || trying { feedback("设置自动保存") }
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
        let matches = KeySlot.allCases.filter { binding($0) == key }
        guard let first = matches.first else { lastTest = nil; feedback("此按键未绑定动作"); return }
        if profile[first].mode == .doublePress {
            guard let (previous, start) = lastTest, key == previous, time - start <= NSEvent.doubleClickInterval else {
                lastTest = (key, time)
                feedback("已收到第一次，请再按一次")
                return
            }
        }
        lastTest = nil
        feedback("已识别 · " + matches.map(\.title).joined(separator: " / "))
    }
}
