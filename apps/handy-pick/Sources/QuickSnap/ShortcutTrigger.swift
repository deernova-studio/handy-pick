import AppKit
import ApplicationServices
import QuickSnapCore

/// Only key codes and modifier flags are inspected; typed text is never read or logged.
final class ShortcutTrigger {
    enum Invocation {
        case direct(ShortcutAction)
        case shared(Set<ShortcutAction>, at: CGPoint)
    }
    private struct MousePress {
        let button: Int64
        let point: CGPoint
        let time: TimeInterval
    }

    static let syntheticEventTag: Int64 = 0x51534E4150
    var bindings: [ShortcutAction: ShortcutBinding] = [:]
    var mode: ShortcutMode = .doublePress
    var onAction: ((Invocation, pid_t) -> Void)?
    var onInteraction: (() -> Void)?
    var onRecorded: ((ShortcutBinding?) -> Void)?
    var onRecordingHint: ((String) -> Void)?
    var suspended = false {
        didSet {
            if suspended { recognizer.cancel(); mouseOrigin = nil; modifierCandidate = nil; middle.cancel() }
        }
    }
    private(set) var recording = false
    private var active = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var localMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var frontmostPID: Int32 = 0
    private var recognizer = ShortcutRecognizer(interval: NSEvent.doubleClickInterval)
    private var gestureBinding: ShortcutBinding?
    private var mouseOrigin: MousePress?
    private let middle = MiddleClicks()
    private var keyGate = KeyPressGate()
    private var heldModifiers: Set<UInt16> = []
    private var modifierCandidate: UInt16?
    private var generation = 0

    var running: Bool { active && tap != nil }

    @discardableResult func start(active: Bool) -> Bool {
        self.active = active
        guard active || recording else { stop(); return true }
        if tap != nil { return true }
        guard AXIsProcessTrusted() else { self.active = false; return false }
        frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
            if pid != self.frontmostPID {
                self.recognizer.cancel()
                self.middle.cancel()
                self.mouseOrigin = nil
                self.onInteraction?()
            }
            self.frontmostPID = pid
        }
        let types: [CGEventType] = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .keyDown, .keyUp, .flagsChanged
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<ShortcutTrigger>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.middle.cancel()
                if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            return owner.process(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { stop(); return false }
        tap = port
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        // Covers events addressed directly to this app while the shortcut recorder is open.
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self] event in
            guard let self, self.recording, let cg = event.cgEvent else { return event }
            return self.process(cg.type, cg) ? nil : event
        }
        return true
    }

    func beginRecording() -> Bool {
        middle.cancel()
        generation &+= 1
        recognizer.cancel(); mouseOrigin = nil
        modifierCandidate = nil; keyGate.reset(); heldModifiers.removeAll()
        recording = true
        guard start(active: active) else { recording = false; return false }
        return true
    }

    func cancelRecording() {
        generation &+= 1
        recording = false; modifierCandidate = nil; recognizer.cancel()
        if !active { stop() }
    }

    private func record(_ value: ShortcutBinding?) {
        recording = false; modifierCandidate = nil; recognizer.cancel()
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.onRecorded?(value)
        }
    }

    private func acceptRecordedBinding(_ value: ShortcutBinding) {
        if mode.accepts(value) {
            record(value)
            return
        }
        let hint = mode == .chord ? "请按修饰键 + 主键" : "请换一个按键"
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recording, self.generation == token else { return }
            self.onRecordingHint?(hint)
        }
    }

    private func process(_ type: CGEventType, _ event: CGEvent) -> Bool {
        // Generated copy and paste events must never trigger another HandyPick shortcut.
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag { return false }
        let code = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let modifier = type == .flagsChanged ? completedModifierPress(code, flags: event.flags) : nil
        if [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            modifierCandidate = nil
            if case .modifier = gestureBinding { recognizer.cancel() }
            let pressedMouse = type == .otherMouseDown ? event.getIntegerValueField(.mouseEventButtonNumber) : nil
            if pressedMouse != 2 { middle.releaseToSystem() }
            if case .mouse(let button) = gestureBinding, pressedMouse != button { recognizer.cancel() }
            if let origin = mouseOrigin, pressedMouse != origin.button { mouseOrigin = nil }
            if type != .keyDown || keyGate.heldResult(code: code) == nil {
                onInteraction?()
            }
        }
        if recording {
            if type == .otherMouseDown {
                let value = ShortcutBinding.mouse(event.getIntegerValueField(.mouseEventButtonNumber))
                acceptRecordedBinding(value)
                return true
            } else if type == .keyDown {
                if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
                if code == 53 { record(nil); return true }
                let value = ShortcutBinding.key(code, flags & ShortcutBinding.modifierMask)
                acceptRecordedBinding(value)
                return true
            } else if let modifier, mode == .doublePress {
                acceptRecordedBinding(modifier)
                // Modifier state continues to flow to the OS so it can never become stuck.
            }
            return false
        }
        // Pair releases even while the screenshot overlay temporarily suspends shortcuts.
        if type == .keyUp { return keyGate.up(code: code) == .consume }
        if type == .keyDown, let held = keyGate.heldResult(code: code) { return held == .consume }
        guard active, !suspended else { return false }
        let pressedBinding: ShortcutBinding
        switch type {
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            pressedBinding = .mouse(event.getIntegerValueField(.mouseEventButtonNumber))
        case .keyDown:
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
            pressedBinding = .key(code, flags & ShortcutBinding.modifierMask)
        case .flagsChanged:
            guard let modifier else { return false }
            pressedBinding = modifier
        default:
            return false
        }
        let actions = Set(bindings.compactMap { $0.value == pressedBinding ? $0.key : nil })
        guard !actions.isEmpty,
              mode.accepts(pressedBinding) else { return false }
        switch pressedBinding {
        case .mouse(let selected):
            if selected == 2 {
                switch middle.receive(event, target: frontmostPID) {
                case .pass: return false
                case .waiting: return true
                case .doubleClick:
                    deliver(pressedBinding, actions: actions, gesture: .init(target: frontmostPID, point: event.location))
                    return true
                }
            }
            if type == .otherMouseDown {
                mouseOrigin = MousePress(button: selected, point: event.location,
                                         time: TimeInterval(event.timestamp) / 1_000_000_000)
            } else if let origin = mouseOrigin, origin.button == selected {
                let distance = hypot(event.location.x - origin.point.x, event.location.y - origin.point.y)
                if distance > 6 {
                    mouseOrigin = nil
                    recognizer.cancel()
                } else if type == .otherMouseUp {
                    mouseOrigin = nil
                    press(pressedBinding, actions: actions, at: event.location, time: origin.time)
                }
            }
            return true
        case .key:
            let allowShortcut = mode.allowsActivation(for: pressedBinding, focusAllowsShortcut: TypingFocus.allowsShortcut(for: frontmostPID))
            if !allowShortcut { recognizer.cancel() }
            let result = keyGate.down(binding: pressedBinding, code: code, flags: flags, repeating: false, allowShortcut: allowShortcut)
            if result == .press { press(pressedBinding, actions: actions, at: .zero) }
            return result != .pass
        case .modifier:
            press(pressedBinding, actions: actions, at: .zero)
            return false
        }
    }

    private func completedModifierPress(_ code: UInt16, flags: CGEventFlags) -> ShortcutBinding? {
        if code == 57 { return .modifier(code) } // Caps Lock emits one transition per press.
        if heldModifiers.remove(code) != nil {
            guard modifierCandidate == code else { return nil }
            modifierCandidate = nil
            return .modifier(code)
        }
        guard Self.modifierFlag(code).map({ flags.contains($0) }) == true else { return nil }
        heldModifiers.insert(code)
        // Count a modifier on release only when it was tapped by itself.
        if recording || (active && !suspended) {
            modifierCandidate = heldModifiers.count == 1 ? code : nil
        }
        return nil
    }

    private func press(_ pressedBinding: ShortcutBinding, actions: Set<ShortcutAction>, at point: CGPoint,
                       time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if gestureBinding != pressedBinding {
            recognizer.cancel()
            gestureBinding = pressedBinding
        }
        guard let gesture = recognizer.press(mode: mode, at: time, point: point, target: frontmostPID) else { return }
        deliver(pressedBinding, actions: actions, gesture: gesture)
    }

    private func deliver(_ pressedBinding: ShortcutBinding, actions: Set<ShortcutAction>, gesture: ClickRecognizer.Gesture) {
        let invocation: Invocation
        if actions.count == 1, let action = actions.first {
            invocation = .direct(action)
        } else {
            let pointer: CGPoint
            if case .mouse = pressedBinding { pointer = gesture.point }
            else { pointer = CGEvent(source: nil)?.location ?? gesture.point }
            invocation = .shared(actions, at: pointer)
        }
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, !self.recording, !self.suspended, self.generation == token else { return }
            guard self.mode.allowsActivation(for: pressedBinding,
                focusAllowsShortcut: TypingFocus.allowsShortcut(for: gesture.target)) else { return }
            self.onAction?(invocation, gesture.target)
        }
    }

    private static func modifierFlag(_ code: UInt16) -> CGEventFlags? {
        switch code {
        case 54, 55: return .maskCommand
        case 56, 60: return .maskShift
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 63: return .maskSecondaryFn
        default: return nil
        }
    }

    func stop() {
        middle.releaseToSystem()
        generation &+= 1; active = false; recording = false; suspended = false
        recognizer.cancel(); gestureBinding = nil; mouseOrigin = nil
        keyGate.reset(); heldModifiers.removeAll(); modifierCandidate = nil
        if let observer = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        activationObserver = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }; localMonitor = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil
    }
    deinit { stop() }
}

/// Hold only a bound middle button until it is known to be a shortcut.
/// A single click must reach the app as a matched down/up pair, exactly once.
private final class MiddleClicks {
    enum Result { case pass, waiting, doubleClick }
    private var events: [CGEvent] = []
    private var timeout: Timer?
    private var target: pid_t = 0

    func receive(_ event: CGEvent, target: pid_t) -> Result {
        let interval = NSEvent.doubleClickInterval
        if event.type == .otherMouseDown {
            if let first = events.first {
                let elapsed = Double(event.timestamp) - Double(first.timestamp)
                if events.count != 2 || self.target != target || elapsed < 0 ||
                    elapsed > interval * 1_000_000_000 || moved(event, from: first) {
                    releaseToSystem()
                }
            }
            guard let down = event.copy() else { releaseToSystem(); return .pass }
            self.target = target
            events.append(down)
            timeout?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.releaseToSystem() }
            timeout = timer
            RunLoop.main.add(timer, forMode: .common)
            return .waiting
        }
        // After a hold or a drag, the original down has already been forwarded.
        guard let down = events.last, down.type == .otherMouseDown else { return .pass }
        if moved(event, from: down) {
            // Post the first drag after its delayed down, in the same event stream.
            guard let next = event.copy() else { releaseToSystem(); return .pass }
            events.append(next)
            releaseToSystem()
            return .waiting
        }
        guard event.type == .otherMouseUp else { return .waiting }
        if events.count == 3 {
            cancel()
            return .doubleClick
        }
        guard let up = event.copy() else { releaseToSystem(); return .pass }
        events.append(up)
        return .waiting
    }

    private func moved(_ event: CGEvent, from down: CGEvent) -> Bool {
        hypot(event.location.x - down.location.x, event.location.y - down.location.y) > 6
    }

    func cancel() {
        timeout?.invalidate()
        timeout = nil
        events.removeAll()
    }

    func releaseToSystem() {
        guard !events.isEmpty else { return }
        defer { cancel() }
        // Never deliver a deferred click to a newly activated app.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target else { return }
        for event in events {
            event.setIntegerValueField(.eventSourceUserData, value: ShortcutTrigger.syntheticEventTag)
            event.post(tap: .cgSessionEventTap)
        }
    }
}
