import AppKit
import QuickSnapCore

enum KeySlot: String, Codable, CaseIterable, Identifiable {
    case panel, copy, paste, capture, pin
    var id: String { rawValue }
    var title: String {
        switch self {
        case .panel: return L10n.text("keys.panel")
        case .copy: return L10n.text("action.copy")
        case .paste: return L10n.text("action.paste")
        case .capture: return L10n.text("action.capture")
        case .pin: return L10n.text("keys.pin")
        }
    }
    var action: ShortcutAction? {
        switch self {
        case .panel, .pin: return nil
        case .copy: return .copy
        case .paste: return .paste
        case .capture: return .capture
        }
    }
}

struct ShortcutSpec: Codable, Equatable {
    var binding: ShortcutBinding
    var mode: ShortcutMode
}

struct ShortcutProfile: Codable {
    var panel = ShortcutSpec(binding: .key(4, 1 << 19), mode: .chord)
    var copy = ShortcutSpec(binding: .mouse(2), mode: .doublePress)
    var paste = ShortcutSpec(binding: .key(9, (1 << 18) | (1 << 19)), mode: .doublePress)
    var capture = ShortcutSpec(binding: .key(1, (1 << 18) | (1 << 19)), mode: .doublePress)
    var pin = ShortcutSpec(binding: .key(35, 1 << 19), mode: .chord)
    // This switch temporarily mirrors Copy. The individual shortcuts (including
    // shared pairs) remain available when the switch is turned off.
    private(set) var shared = false

    subscript(slot: KeySlot) -> ShortcutSpec {
        get {
            switch slot {
            case .panel: return panel
            case .copy: return copy
            case .paste: return shared ? copy : paste
            case .capture: return shared ? copy : capture
            case .pin: return pin
            }
        }
        set {
            switch slot {
            case .panel: panel = newValue
            case .copy: copy = newValue
            case .paste: paste = newValue
            case .capture: capture = newValue
            case .pin: pin = newValue
            }
        }
    }

    func matchingSlots(for binding: ShortcutBinding) -> [KeySlot] {
        KeySlot.allCases.filter { self[$0].binding == binding }
    }

    mutating func setShared(_ enabled: Bool) {
        shared = enabled
        guard !enabled else { return }
        // Copy may have been changed to a hidden shortcut while sharing.
        // One physical key cannot have competing single and double triggers.
        if paste.binding == copy.binding { paste.mode = copy.mode }
        if capture.binding == copy.binding { capture.mode = copy.mode }
    }

    private static let preferenceKey = "shortcutProfile"
    static func load() throws -> (profile: Self, reassigned: [KeySlot]) {
        let defaults = UserDefaults.standard
        var profile: Self
        if let data = defaults.data(forKey: preferenceKey) {
            profile = try JSONDecoder().decode(Self.self, from: data)
        } else {
            profile = legacyProfile(defaults)
        }
        let reassigned = profile.resolveHistoryConflicts()
        if !reassigned.isEmpty { try profile.save() }
        return (profile, reassigned)
    }

    private static func legacyProfile(_ defaults: UserDefaults) -> Self {
        // Preserve v0.5.x settings, including manually shared pairs.
        var profile = Self()
        let mode = defaults.string(forKey: "shortcutMode").flatMap(ShortcutMode.init(rawValue:)) ?? .doublePress
        let previous = ShortcutSettings(defaults: defaults).bindings(for: mode)
        for slot in KeySlot.allCases {
            guard let action = slot.action, let binding = previous[action] else { continue }
            profile[slot] = ShortcutSpec(binding: binding, mode: mode)
        }
        if profile.copy == profile.paste && profile.copy == profile.capture {
            profile.shared = true
            profile.paste = Self().paste
            profile.capture = Self().capture
        }
        return profile
    }

    // Reserve hidden bindings as well, so restoring the individual rows can
    // never turn an existing action into a history command.
    private var actionBindings: [ShortcutBinding] { [copy.binding, paste.binding, capture.binding] }

    private mutating func resolveHistoryConflicts() -> [KeySlot] {
        var reassigned: [KeySlot] = []
        for slot in [KeySlot.panel, .pin] {
            let other = slot == .panel ? pin : panel
            let occupied = actionBindings + [other.binding]
            guard occupied.contains(self[slot].binding) else { continue }
            let code: UInt16 = slot == .panel ? 4 : 35 // H or P
            let masks: [NSEvent.ModifierFlags] = [
                .option, [.control, .option], [.shift, .option], [.control, .shift, .option]
            ]
            var choices = masks.map { ShortcutBinding.key(code, UInt64($0.rawValue)) }
            // With four other slots, one of these five choices is always free.
            choices.append(.key(slot == .panel ? 11 : 34, 1 << 19)) // ⌥B or ⌥I
            if let binding = choices.first(where: { !occupied.contains($0) }) {
                self[slot] = ShortcutSpec(binding: binding, mode: .chord)
                reassigned.append(slot)
            }
        }
        return reassigned
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        UserDefaults.standard.set(data, forKey: Self.preferenceKey)
    }

    func problem(for slot: KeySlot) -> String? {
        let spec = self[slot]
        let binding = spec.binding
        guard spec.mode.accepts(binding) else { return L10n.text("keys.modifierRequired") }
        if slot.action == nil && spec.mode != .chord { return L10n.text("keys.chordRequired") }
        if case .key(let code, let mask) = binding {
            let flags = NSEvent.ModifierFlags(rawValue: UInt(mask))
            if flags == [.option], [18, 19, 20, 21, 23, 22, 26, 28, 25].contains(code) {
                return L10n.text("keys.reserved")
            }
            if (flags == [.command] && [0, 6, 7, 8, 9, 12, 13, 35, 37, 46, 49].contains(code)) ||
                (flags == [.command, .shift] && [20, 21, 23].contains(code)) {
                return L10n.format("keys.systemConflict", binding.displayName)
            }
            if mask == 1 << 17 && ShortcutBinding.key(code, 0).needsTypingProtection {
                return L10n.text("keys.modifiers")
            }
        }
        for other in KeySlot.allCases where other != slot {
            // History commands must also avoid the temporarily hidden rows.
            let otherSpec: ShortcutSpec
            if slot.action == nil && other == .paste { otherSpec = paste }
            else if slot.action == nil && other == .capture { otherSpec = capture }
            else { otherSpec = self[other] }
            guard otherSpec.binding == binding else { continue }
            if slot.action == nil || other.action == nil {
                return L10n.format("keys.conflict", other.title)
            }
            if spec.mode != otherSpec.mode {
                return L10n.format("keys.shareConflict", other.title)
            }
        }
        return nil
    }
}
