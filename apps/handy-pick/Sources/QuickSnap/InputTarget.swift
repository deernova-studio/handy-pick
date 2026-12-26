import AppKit
import ApplicationServices
import QuickSnapCore

struct InputTarget: @unchecked Sendable {
    enum Action {
        case copy(String)
        case copyFocused(InputTarget)
        case unknownSelection
        case paste(InputTarget)
        case unavailable
    }
    private enum Selection {
        case text(String)
        case unreadableRange(AXUIElement)
        case empty
        case unknown
    }
    let element: AXUIElement
    let pid: pid_t
    var isEmbeddedTerminal = false

    // Blocking AX calls stay on worker queues, including focus checks.
    // A shared absolute deadline covers all retries, not one budget per attribute.
    private static let queue = DispatchQueue(label: "handypick.accessibility", qos: .userInitiated)
    private static let requestKey = "handypick.ax.request"
    private final class Request: @unchecked Sendable {
        let deadline: TimeInterval
        private let lock = NSLock()
        private var cancelled = false
        init(deadline: TimeInterval) { self.deadline = deadline }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var remaining: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return cancelled ? 0 : deadline - ProcessInfo.processInfo.systemUptime
        }
    }
    private static func perform<T>(until deadline: TimeInterval, _ operation: @escaping () -> T) async -> T {
        let request = Request(deadline: deadline)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    Thread.current.threadDictionary[requestKey] = request
                    defer { Thread.current.threadDictionary.removeObject(forKey: requestKey) }
                    continuation.resume(returning: operation())
                }
            }
        } onCancel: { request.cancel() }
    }
    private static func prepare(_ element: AXUIElement) -> Bool {
        guard let request = Thread.current.threadDictionary[requestKey] as? Request else { return false }
        let remaining = request.remaining
        guard remaining > 0 else { return false }
        AXUIElementSetMessagingTimeout(element, Float(min(0.05, remaining)))
        return true
    }

    @MainActor static func resolve(at point: CGPoint, foregroundPID: pid_t, actions: Set<ShortcutAction>) async -> Action {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.9
        let enabled = await perform(until: deadline) {
            let app = AXUIElementCreateApplication(foregroundPID)
            // Chromium enables its basic accessibility tree on the first app
            // role query. A system-wide hit test alone may only see browser chrome.
            _ = attribute(app, kAXRoleAttribute)
            return enableElectronAccessibility(app, pid: foregroundPID)
        }
        if enabled { try? await Task.sleep(for: .milliseconds(100)) }
        var fallback: Action = .unavailable
        for attempt in 0..<4 {
            guard stillTargets(foregroundPID) else { return .unavailable }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            let result = await perform(until: deadline) {
                action(at: point, pid: foregroundPID, allowed: actions)
            }
            guard stillTargets(foregroundPID) else { return .unavailable }
            if let result {
                // A confirmed editor may expose its selection after a retry.
                // Once found, keep it distinct from an unclassified surface.
                guard case .unknownSelection = result else { return result }
                fallback = .unknownSelection
            }
            if attempt < 3, ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
        return stillTargets(foregroundPID) ? fallback : .unavailable
    }

    @MainActor private static func stillTargets(_ pid: pid_t) -> Bool {
        !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private static func action(at point: CGPoint, pid: pid_t, allowed: Set<ShortcutAction>) -> Action? {
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard prepare(system),
              AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hit, &hitPID) == .success, hitPID > 0,
              hitPID != ProcessInfo.processInfo.processIdentifier else { return nil }
        // Copy and paste belong to the foreground app.
        if hitPID != pid { return .unavailable }
        let canCopy = allowed.contains(.copy)
        let canPaste = allowed.contains(.paste)
        if let copy = copyAction(for: selection(at: hit, point: point), pid: pid) {
            return canCopy ? copy : .unavailable
        }
        if let input = input(at: point, hit: hit, pid: pid) {
            if input.isEmbeddedTerminal {
                // The helper textarea's selection does not describe the terminal's selection.
                return canCopy ? .copyFocused(input) : .unavailable
            }
            // A hit may be a web child or a containing group. Paste + screenshot
            // needs the same empty-selection guarantee as a three-way binding.
            let selection = selection(of: input.element)
            if let copy = copyAction(for: selection, pid: pid) {
                return canCopy ? copy : .unavailable
            }
            guard canPaste else { return .unavailable }
            guard case .empty = selection else { return .unknownSelection }
            return .paste(input)
        }
        if canConfirmBackground(hit, at: point, pid: pid) {
            return .unavailable
        }
        return nil
    }

    private static func canConfirmBackground(_ hit: AXUIElement, at point: CGPoint, pid: pid_t) -> Bool {
        let role = attribute(hit, kAXRoleAttribute) as? String
        let background = role == kAXWindowRole as String
            ? isConfirmedWindowBackground(hit, at: point)
            : isConfirmedBackgroundElement(hit)
        guard background else { return false }
        let app = AXUIElementCreateApplication(pid)
        if let focused = elementAttribute(app, kAXFocusedUIElementAttribute),
           let rect = bounds(of: focused), rect.contains(point) {
            guard let role = attribute(focused, kAXRoleAttribute) as? String else { return false }
            // A focused window covers all its controls; it is not an editor.
            if !["AXWindow", "AXApplication"].contains(role),
               !isConfirmedBackgroundElement(focused) { return false }
        }
        return true
    }

    private static func isConfirmedWindowBackground(_ window: AXUIElement, at point: CGPoint) -> Bool {
        guard attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole as String,
              let frame = bounds(of: window), frame.contains(point),
              let close = elementAttribute(window, kAXCloseButtonAttribute),
              let chrome = bounds(of: close), frame.contains(chrome),
              let children = attribute(window, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        var hasExposedContent = false
        for child in children {
            guard let rect = bounds(of: child), !rect.contains(point),
                  let role = attribute(child, kAXRoleAttribute) as? String else { return false }
            if !["AXToolbar", "AXUnknown", "AXWindow"].contains(role),
               rect.minY >= chrome.maxY, !rect.isEmpty, frame.intersects(rect) {
                hasExposedContent = true
            }
        }
        return (chrome.minY <= point.y && point.y < chrome.maxY) || hasExposedContent
    }

    private static func isConfirmedBackgroundElement(_ start: AXUIElement) -> Bool {
        var current = start
        var confirmedLeaf = false
        var needsReadOnlyWebArea = false
        for _ in 0..<12 {
            guard let role = attribute(current, kAXRoleAttribute) as? String else { return false }
            if ["AXTextArea", "AXTextField", "AXComboBox", "AXUnknown"].contains(role) { return false }
            if ["AXWindow", "AXApplication"].contains(role) { return confirmedLeaf && !needsReadOnlyWebArea }
            let editable = attribute(current, kAXIsEditableAttribute) as? Bool
            if editable == true || webEditableHost(of: current) != nil { return false }
            if role == "AXWebArea" {
                // Chromium exposes blank document space as AXWebArea, without
                // AXEditable. Its text and selection setters still report read-only.
                guard editable == false || hasReadOnlyWebText(current) else { return false }
                confirmedLeaf = true
                needsReadOnlyWebArea = false
            } else if ["AXGroup", "AXScrollArea"].contains(role) {
                if editable == false {
                    confirmedLeaf = true
                } else if !confirmedLeaf {
                    // The same generic AX roles are used in native custom views.
                    // Require a read-only web document above an unmarked hit.
                    guard hasReadOnlyWebText(current) else { return false }
                    needsReadOnlyWebArea = true
                }
            } else if ["AXButton", "AXImage", "AXStaticText", "AXLink", "AXToolbar", "AXMenuBar", "AXMenuItem"].contains(role) {
                confirmedLeaf = true
            } else { return false }
            guard let parent = elementAttribute(current, kAXParentAttribute), !CFEqual(parent, current) else { return false }
            current = parent
        }
        return false
    }

    private static func hasReadOnlyWebText(_ element: AXUIElement) -> Bool {
        let (ancestorStatus, _) = readAttribute(element, "AXEditableAncestor")
        return (ancestorStatus == .attributeUnsupported || ancestorStatus == .noValue)
            && isSettable(element, kAXValueAttribute) == false
            && isSettable(element, kAXSelectedTextAttribute) == false
    }

    private static func copyAction(for selection: Selection, pid: pid_t) -> Action? {
        switch selection {
        case .text(let text):
            return .copy(text)
        case .unreadableRange(let element):
            return .copyFocused(InputTarget(element: element, pid: pid))
        case .empty, .unknown:
            return nil
        }
    }

    private static func selection(at start: AXUIElement, point: CGPoint) -> Selection {
        var current: AXUIElement? = start
        let deadline = ProcessInfo.processInfo.systemUptime + 0.35
        for depth in 0..<12 {
            guard let element = current, ProcessInfo.processInfo.systemUptime < deadline else { break }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            // Stop before window/application containers, which can expose a stale
            // selection belonging to an unrelated editor elsewhere in the window.
            if [kAXWindowRole as String, kAXApplicationRole as String].contains(role) { break }
            let isField = [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String].contains(role)
            let checkMarker = !isField && (depth == 0 || role == "AXWebArea")
            let result = selection(of: element, webPoint: checkMarker ? point : nil)
            switch result {
            case .text, .unreadableRange: return result
            case .empty, .unknown: break
            }
            // Do not inherit a selection from a surrounding web page when the
            // gesture is inside a different text field with an empty selection.
            if isField { return result }
            guard let parent = elementAttribute(element, kAXParentAttribute), !CFEqual(parent, element) else { break }
            current = parent
        }
        return .unknown
    }

    // WebKit can expose a document selection only through text markers. Even
    // unrelated nodes report that same range, so check its screen bounds first.
    private static func webSelection(in element: AXUIElement, at point: CGPoint) -> String? {
        guard let marker = attribute(element, "AXSelectedTextMarkerRange"),
              let value = parameterizedAttribute(element, "AXBoundsForTextMarkerRange", marker),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgRect, &rect),
              !rect.isEmpty, !rect.isInfinite else { return nil }
        if !rect.contains(point) {
            // WebKit snaps the selection to glyph boundaries. Allow one extra
            // character on the same text, but don't extend into page whitespace.
            guard rect.insetBy(dx: -min(rect.height, 24), dy: -3).contains(point),
                  attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole as String,
                  bounds(of: element)?.intersects(rect) == true else { return nil }
        }
        guard let text = parameterizedAttribute(element, "AXStringForTextMarkerRange", marker) as? String,
              !text.isEmpty else { return nil }
        return text
    }

    /// A missing string is inconclusive. Check the range before allowing paste.
    private static func selection(of element: AXUIElement, afterFocus: Bool = false, webPoint: CGPoint? = nil) -> Selection {
        guard attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole as String,
              !isTerminalHelper(element) else { return .unknown }
        let text = attribute(element, kAXSelectedTextAttribute) as? String
        if let text, !text.isEmpty { return .text(text) }

        let (_, value) = readAttribute(element, kAXSelectedTextRangeAttribute)
        let primary = value.flatMap(textRange)
        if let value, let primary, primary.length > 0 {
            return selection(for: value, in: element)
        }
        if let webPoint, let text = webSelection(in: element, at: webPoint) {
            return .text(text)
        }

        // An empty primary caret can coexist with a second, nonempty selection.
        let (rangesStatus, values) = readAttribute(element, kAXSelectedTextRangesAttribute)
        if let ranges = values as? [CFTypeRef] {
            var hasInvalidRange = false
            for value in ranges {
                guard let range = textRange(value) else { hasInvalidRange = true; continue }
                // Native Copy preserves all disjoint selections and their formats.
                if range.length > 0 { return .unreadableRange(element) }
            }
            if hasInvalidRange { return .unknown }
            return primary != nil || !ranges.isEmpty ? .empty : .unknown
        }

        guard primary != nil else { return .unknown }
        // Chrome can report a valid empty caret but fail the optional multi-range
        // query until the field gets focus. Only proceed to focus in that case.
        if !afterFocus && rangesStatus == .failure { return .empty }
        return rangesStatus == .attributeUnsupported || rangesStatus == .noValue ? .empty : .unknown
    }

    private static func textRange(_ value: CFTypeRef) -> CFRange? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range),
              range.location >= 0, range.location != NSNotFound, range.length >= 0 else { return nil }
        return range
    }

    private static func selection(for value: CFTypeRef, in element: AXUIElement) -> Selection {
        if let text = parameterizedAttribute(element, kAXStringForRangeParameterizedAttribute, value) as? String,
           !text.isEmpty {
            return .text(text)
        }
        return .unreadableRange(element)
    }

    private static func enableElectronAccessibility(_ app: AXUIElement, pid: pid_t) -> Bool {
        guard AXIsProcessTrusted(), pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return false }
        // Electron documents this opt-in for third-party accessibility clients:
        // https://www.electronjs.org/docs/latest/tutorial/accessibility#macos
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        guard FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path) else { return false }
        let name = "AXManualAccessibility"
        guard attribute(app, name) as? Bool != true else { return false }
        guard prepare(app) else { return false }
        return AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue) == .success
    }

    private static func input(at point: CGPoint, hit: AXUIElement, pid hitPID: pid_t) -> InputTarget? {
        if let terminal = focusedTerminal(at: point, hit: hit, hitPID: hitPID) { return terminal }
        if let terminal = focusedEmbeddedTerminal(at: point, hit: hit, hitPID: hitPID) { return terminal }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.35
        var current: AXUIElement? = hit
        // Text inside a web editor may be a child of the editable control.
        for _ in 0..<12 {
            guard let element = current, ProcessInfo.processInfo.systemUptime < deadline else { break }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            let secure = (attribute(element, kAXSubroleAttribute) as? String) == (kAXSecureTextFieldSubrole as String)
            // Secure fields reject content reads, not user-initiated paste.
            if secure { return target(for: element) }
            // Chromium advertises this only for editable nodes. A contenteditable host
            // need not support replacing its whole AXValue or AXSelectedText via AX.
            if let host = webEditableHost(of: element), let target = target(for: host, webHost: true), target.pid == hitPID {
                return target
            }
            let textRole = [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String].contains(role)
            let editable = attribute(element, kAXIsEditableAttribute) as? Bool
            if textRole, editable == false || attribute(element, kAXEnabledAttribute) as? Bool == false { return nil }
            // Avoid slow editability queries on unrelated ancestors and static text children.
            let candidate = textRole || (role == kAXGroupRole as String && editable == true)
            if candidate, let target = target(for: element), target.pid == hitPID { return target }
            // An explicit non-editable text control must not inherit eligibility from a parent.
            if textRole { break }
            guard let parent = elementAttribute(element, kAXParentAttribute), !CFEqual(parent, element) else { break }
            current = parent
        }
        // Some web hit tests return a containing group instead of the editor. Use
        // the focused control only when the pointer is inside its own bounds and
        // the topmost hit still belongs to the same foreground application.
        guard let focused = elementAttribute(AXUIElementCreateApplication(hitPID), kAXFocusedUIElementAttribute) else { return nil }
        let webHost = webEditableHost(of: focused)
        let candidate = webHost ?? focused
        guard let target = target(for: candidate, webHost: webHost != nil),
              let bounds = bounds(of: candidate),
              InputPolicy.canUseFocusedInput(at: point, bounds: bounds, hitPID: hitPID,
                  focusedPID: target.pid, foregroundPID: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) else { return nil }
        return target
    }

    private static func focusedTerminal(at point: CGPoint, hit: AXUIElement, hitPID: pid_t) -> InputTarget? {
        guard let bundleID = NSRunningApplication(processIdentifier: hitPID)?.bundleIdentifier,
              let terminal = InputPolicy.NativeTerminal(rawValue: bundleID) else { return nil }
        let app = AXUIElementCreateApplication(hitPID)
        guard let focused = elementAttribute(app, kAXFocusedUIElementAttribute) else { return nil }
        var focusedPID: pid_t = 0
        guard AXUIElementGetPid(focused, &focusedPID) == .success,
              let rect = bounds(of: focused),
              InputPolicy.canPasteTerminal(terminal, hitIsFocused: CFEqual(hit, focused),
                role: attribute(focused, kAXRoleAttribute) as? String ?? "",
                secure: attribute(focused, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole as String,
                enabled: attribute(focused, kAXEnabledAttribute) as? Bool,
                point: point, bounds: rect, hitPID: hitPID, focusedPID: focusedPID,
                foregroundPID: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) else { return nil }
        return InputTarget(element: focused, pid: focusedPID)
    }

    private static func focusedEmbeddedTerminal(at point: CGPoint, hit: AXUIElement, hitPID: pid_t) -> InputTarget? {
        let app = AXUIElementCreateApplication(hitPID)
        guard let focused = elementAttribute(app, kAXFocusedUIElementAttribute) else { return nil }
        var focusedPID: pid_t = 0
        guard AXUIElementGetPid(focused, &focusedPID) == .success, focusedPID == hitPID else { return nil }
        guard isTerminalHelper(focused),
              let role = attribute(focused, kAXRoleAttribute) as? String,
              [kAXTextAreaRole as String, kAXTextFieldRole as String].contains(role),
              attribute(focused, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole as String,
              attribute(focused, kAXEnabledAttribute) as? Bool != false else { return nil }
        // The helper textarea only covers the cursor, so check its xterm surface.
        let focusAncestors = ancestors(of: focused)
        let hitAncestors = ancestors(of: hit)
        let hitIsContainer = ["AXGroup", "AXWebArea", "AXScrollArea"].contains(attribute(hit, kAXRoleAttribute) as? String ?? "")
        for surface in focusAncestors {
            let classes = attribute(surface, kAXDOMClassListAttribute as String) as? [String] ?? []
            guard InputPolicy.isEmbeddedTerminalSurface(classes: classes) else { continue }
            let hitInside = hitAncestors.contains(where: { CFEqual($0, surface) })
            let hitAbove = hitIsContainer && ancestors(of: surface).contains(where: { CFEqual($0, hit) })
            guard let rect = bounds(of: surface),
                  InputPolicy.canUseEmbeddedTerminalSurface(
                    hitInsideSurface: hitInside, hitIsAncestorContainer: hitAbove,
                    point: point, bounds: rect, hitPID: hitPID,
                    focusedPID: hitPID, foregroundPID: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0) else { continue }
            return InputTarget(element: focused, pid: hitPID, isEmbeddedTerminal: true)
        }
        return nil
    }

    private static func ancestors(of start: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = [], current: AXUIElement? = start
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        for _ in 0..<12 {
            guard let element = current, ProcessInfo.processInfo.systemUptime < deadline else { break }
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            if [kAXWindowRole as String, kAXApplicationRole as String].contains(role) { break }
            result.append(element)
            if role == "AXWebArea" { break }
            guard let parent = elementAttribute(element, kAXParentAttribute), !CFEqual(parent, element) else { break }
            current = parent
        }
        return result
    }

    private static func target(for element: AXUIElement, webHost: Bool = false) -> InputTarget? {
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        let secure = attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole as String
        let editable = attribute(element, kAXIsEditableAttribute) as? Bool
        let valueSettable = isSettable(element, kAXValueAttribute)
        let selectedTextSettable = isSettable(element, kAXSelectedTextAttribute)
        // Chromium can advertise AXEditableAncestor on a read-only text field.
        let confirmedWebHost = webHost && (role == kAXGroupRole as String
            || editable == true || valueSettable == true || selectedTextSettable == true)
        guard !isTerminalHelper(element),
              InputPolicy.canPaste(role: role, secure: secure,
                  enabled: attribute(element, kAXEnabledAttribute) as? Bool, editable: editable,
                  valueSettable: valueSettable == true, selectedTextSettable: selectedTextSettable == true,
                  webEditableHost: confirmedWebHost) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return InputTarget(element: element, pid: pid)
    }

    private static func isTerminalHelper(_ element: AXUIElement) -> Bool {
        (attribute(element, kAXDOMClassListAttribute as String) as? [String])?.contains("xterm-helper-textarea") == true
    }

    private static func webEditableHost(of element: AXUIElement) -> AXUIElement? {
        var names: CFArray?
        guard prepare(element), AXUIElementCopyAttributeNames(element, &names) == .success,
              let names = names as? [String], names.contains("AXEditableAncestor") else { return nil }
        // Requiring the attribute to be advertised matters: Chromium's getter can
        // otherwise return a text-field ancestor even when the queried node is read-only.
        return elementAttribute(element, "AXEditableAncestor")
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions) else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    enum PasteReadiness { case ready, focusLost, unsafeSelection }

    func prepareForPaste() async -> PasteReadiness {
        guard await focusForEditing(), !Task.isCancelled else { return .focusLost }
        // Focusing a field can select its entire contents. Verify the actual
        // focused editor after the focus change, immediately before posting ⌘V.
        return await Self.perform(until: ProcessInfo.processInfo.systemUptime + 0.25) {
            guard let focused = focusedElementOnWorker() else { return .focusLost }
            guard case .empty = Self.selection(of: element, afterFocus: true) else { return .unsafeSelection }
            if !CFEqual(focused, element) {
                guard case .empty = Self.selection(of: focused, afterFocus: true) else { return .unsafeSelection }
            }
            return .ready
        }
    }

    private func focusForEditing() async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        if await isFocused(until: min(deadline, ProcessInfo.processInfo.systemUptime + 0.2)) { return !Task.isCancelled }
        guard !Task.isCancelled else { return false }
        let requested = await Self.perform(until: deadline) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  Self.prepare(element) else { return false }
            return AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        }
        if !requested { return await isFocused(until: deadline) && !Task.isCancelled }
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            if await isFocused(until: deadline) { return !Task.isCancelled }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func isFocused(until deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 0.2) async -> Bool {
        await Self.perform(until: deadline) { focusedElementOnWorker() != nil }
    }

    private func focusedElementOnWorker() -> AXUIElement? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        guard let focused = Self.elementAttribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else {
            return Self.attribute(element, kAXFocusedAttribute) as? Bool == true ? element : nil
        }
        var current = focused
        for _ in 0..<6 {
            if CFEqual(current, element) { return focused }
            guard let parent = Self.elementAttribute(current, kAXParentAttribute), !CFEqual(parent, current) else { return nil }
            current = parent
        }
        return nil
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool? {
        guard prepare(element) else { return nil }
        var result: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(element, name as CFString, &result)
        if status == .attributeUnsupported { return false }
        return status == .success ? result.boolValue : nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        readAttribute(element, name).1
    }

    private static func parameterizedAttribute(_ element: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
        guard prepare(element) else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value)
        return status == .success ? value : nil
    }

    private static func readAttribute(_ element: AXUIElement, _ name: String) -> (AXError, CFTypeRef?) {
        guard prepare(element) else { return (.cannotComplete, nil) }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (status, status == .success ? value : nil)
    }
}
