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
    var profile = ShortcutProfile()
    var onToggleHistory: (() -> Void)?
    var onAction: ((Invocation, pid_t) -> Void)?
    var onInteraction: (() -> Void)?
    var suspended = false {
        didSet {
            if suspended { recognizer.cancel(); mouseOrigin = nil; modifierCandidate = nil; middle.cancel() }
        }
    }
    private var taps: [(port: CFMachPort, source: CFRunLoopSource?)] = []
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

    var running: Bool { !taps.isEmpty }

    @discardableResult func start() -> Bool {
        if running { return true }
        guard AXIsProcessTrusted(), middle.canReplay else { return false }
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
        guard listen(at: .cgSessionEventTap, for: [.leftMouseDown, .rightMouseDown, .keyDown, .keyUp, .flagsChanged]),
              listen(at: .cgAnnotatedSessionEventTap, for: [.otherMouseDown, .otherMouseUp, .otherMouseDragged]),
              listen(at: .cgAnnotatedSessionEventTap, for: [.mouseMoved])
        else { stop(); return false }
        return true
    }

    private func listen(at location: CGEventTapLocation, for types: [CGEventType]) -> Bool {
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let movement = types == [.mouseMoved]
        // Disabling the temporary movement tap can itself generate a disabled
        // notification. It must never reset the independent button listener.
        let onMove: CGEventTapCallBack = { proxy, type, event, refcon in
            if let refcon {
                let owner = Unmanaged<ShortcutTrigger>.fromOpaque(refcon).takeUnretainedValue()
                owner.middle.handleMovement(type, event, proxy: proxy)
            }
            return Unmanaged.passUnretained(event)
        }
        let onPress: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<ShortcutTrigger>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.middle.cancel()
                for tap in owner.taps where tap.port !== owner.middle.moveTap && !CGEvent.tapIsEnabled(tap: tap.port) {
                    CGEvent.tapEnable(tap: tap.port, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            return owner.process(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: location, place: movement ? .tailAppendEventTap : .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: mask, callback: movement ? onMove : onPress,
                userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        if movement { middle.moveTap = port }
        CGEvent.tapEnable(tap: port, enable: !movement)
        taps.append((port, source))
        return true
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
        // Pair releases even while the screenshot overlay temporarily suspends shortcuts.
        if type == .keyUp { return keyGate.up(code: code) == .consume }
        if type == .keyDown, let held = keyGate.heldResult(code: code) { return held == .consume }
        guard running, !suspended else { return false }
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
        if type == .keyDown, pressedBinding == profile.panel.binding {
            let result = keyGate.down(binding: pressedBinding, code: code, flags: flags, repeating: false)
            if result == .press {
                recognizer.cancel()
                let token = generation
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.running, !self.suspended, self.generation == token else { return }
                    self.onToggleHistory?()
                }
            }
            return result != .pass
        }
        let slots = profile.matchingSlots(for: pressedBinding)
        guard let first = slots.first, first.action != nil else { return false }
        let mode = profile[first].mode
        guard mode.accepts(pressedBinding) else { return false }
        let actions = Set(slots.compactMap(\.action))
        switch pressedBinding {
        case .mouse(let selected):
            if selected == 2 {
                switch middle.receive(event, target: frontmostPID) {
                case .pass: return false
                case .waiting: return true
                case .doubleClick:
                    deliver(pressedBinding, mode: mode, actions: actions, gesture: .init(target: frontmostPID, point: event.location))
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
                    press(pressedBinding, mode: mode, actions: actions, at: event.location, time: origin.time)
                }
            }
            return true
        case .key:
            let allowShortcut = mode.allowsActivation(for: pressedBinding, focusAllowsShortcut: TypingFocus.allowsShortcut(for: frontmostPID))
            if !allowShortcut { recognizer.cancel() }
            let result = keyGate.down(binding: pressedBinding, code: code, flags: flags, repeating: false, allowShortcut: allowShortcut)
            if result == .press { press(pressedBinding, mode: mode, actions: actions, at: .zero) }
            return result != .pass
        case .modifier:
            press(pressedBinding, mode: mode, actions: actions, at: .zero)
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
        if running && !suspended {
            modifierCandidate = heldModifiers.count == 1 ? code : nil
        }
        return nil
    }

    private func press(_ pressedBinding: ShortcutBinding, mode: ShortcutMode, actions: Set<ShortcutAction>, at point: CGPoint,
                       time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if gestureBinding != pressedBinding {
            recognizer.cancel()
            gestureBinding = pressedBinding
        }
        guard let gesture = recognizer.press(mode: mode, at: time, point: point, target: frontmostPID) else { return }
        deliver(pressedBinding, mode: mode, actions: actions, gesture: gesture)
    }

    private func deliver(_ pressedBinding: ShortcutBinding, mode: ShortcutMode, actions: Set<ShortcutAction>,
                         gesture: ClickRecognizer.Gesture) {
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
            guard let self, self.running, !self.suspended, self.generation == token else { return }
            guard mode.allowsActivation(for: pressedBinding,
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
        generation &+= 1; suspended = false
        recognizer.cancel(); gestureBinding = nil; mouseOrigin = nil
        keyGate.reset(); heldModifiers.removeAll(); modifierCandidate = nil
        if let observer = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        activationObserver = nil
        for tap in taps {
            CGEvent.tapEnable(tap: tap.port, enable: false); CFMachPortInvalidate(tap.port)
            if let source = tap.source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        }
        taps.removeAll(); middle.moveTap = nil
    }
    deinit { stop() }
}

/// Hold only a bound middle button until it is known to be a shortcut.
/// A single click must reach the app as a matched down/up pair, exactly once.
private final class MiddleClicks {
    enum Result { case pass, waiting, doubleClick }
    private typealias WindowPlace = (frame: CGRect, front: Set<Int>, behind: Set<Int>)
    var moveTap: CFMachPort?
    private var events: [CGEvent] = [] {
        didSet {
            if let moveTap, CGEvent.tapIsEnabled(tap: moveTap) != awaitingSecondClick {
                CGEvent.tapEnable(tap: moveTap, enable: awaitingSecondClick)
            }
        }
    }
    private var awaitingSecondClick: Bool { events.count == 2 && events[1].type == .otherMouseUp }
    private var timeout: Timer?
    private var target: pid_t = 0
    private var clickedPlace: WindowPlace?
    // A copied event can retain its original source tag when posted to a PID.
    // Tag the replay source itself so the annotated tap won't consume it twice.
    private let replaySource = CGEventSource(stateID: .privateState)
    var canReplay: Bool { replaySource != nil }

    init() {
        replaySource?.userData = ShortcutTrigger.syntheticEventTag
    }

    func handleMovement(_ type: CGEventType, _ event: CGEvent, proxy: CGEventTapProxy) {
        guard awaitingSecondClick else { return }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let moveTap, !CGEvent.tapIsEnabled(tap: moveTap) { cancel() }
            return
        }
        guard type == .mouseMoved, moved(event, from: events[0]) else { return }
        // Recheck only once, at the threshold crossing. A window can become
        // active without another mouse or key press (e.g. an AX focus change).
        confirmTargetAndRelease(through: proxy)
    }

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
            if events.isEmpty { clickedPlace = Self.windowPlace(of: down) }
            self.target = target
            events.append(down)
            timeout?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.confirmTargetAndRelease() }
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
        clickedPlace = nil
    }

    private func confirmTargetAndRelease(through proxy: CGEventTapProxy? = nil) {
        guard let first = events.first, let before = clickedPlace, let now = Self.windowPlace(of: first),
              now.frame == before.frame, now.front.isDisjoint(with: before.behind) else { cancel(); return }
        releaseToSystem(through: proxy)
    }

    private static func windowPlace(of click: CGEvent) -> WindowPlace? {
        let window = Int(click.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent))
        guard window > 0,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let numbers = list.map { $0[kCGWindowNumber as String] as? Int ?? 0 }
        guard let index = numbers.firstIndex(of: window),
              let bounds = list[index][kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        return (frame, Set(numbers[..<index]), Set(numbers[(index + 1)...]))
    }

    func releaseToSystem(through proxy: CGEventTapProxy? = nil) {
        guard let first = events.first, let replaySource else { return }
        defer { cancel() }
        let owner = pid_t(clamping: first.getIntegerValueField(.eventTargetUnixProcessID))
        // Never deliver a deferred click to a newly activated app.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target, owner > 0 else { return }
        for event in events {
            event.setSource(replaySource)
            event.setIntegerValueField(.eventSourceUserData, value: ShortcutTrigger.syntheticEventTag)
            if let proxy { event.tapPostEvent(proxy) } else { event.postToPid(owner) }
        }
    }
}
