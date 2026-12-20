import AppKit
import QuickSnapCore

enum KeySlot: String, Codable, CaseIterable, Identifiable {
    case panel, copy, paste, capture, pin
    var id: String { rawValue }
    var title: String {
        switch self {
        case .panel: return "打开历史"
        case .copy: return "复制"
        case .paste: return "粘贴"
        case .capture: return "截图"
        case .pin: return "固定 / 取消固定"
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
    var shared = false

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

    var actions: [ShortcutAction: ShortcutSpec] {
        [.copy: self[.copy], .paste: self[.paste], .capture: self[.capture]]
    }

    private static let preferenceKey = "shortcutProfile"
    static func load() throws -> Self {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: preferenceKey) {
            return try JSONDecoder().decode(Self.self, from: data)
        }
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

    func save() throws {
        let data = try JSONEncoder().encode(self)
        UserDefaults.standard.set(data, forKey: Self.preferenceKey)
    }

    func problem(for slot: KeySlot) -> String? {
        let spec = self[slot]
        let binding = spec.binding
        guard spec.mode.accepts(binding) else { return "单次触发需要修饰键和主键" }
        if slot.action == nil && spec.mode != .chord { return "请使用键盘组合键" }
        if case .key(let code, let mask) = binding {
            let flags = NSEvent.ModifierFlags(rawValue: UInt(mask))
            if flags == [.option], [18, 19, 20, 21, 23, 22, 26, 28, 25].contains(code) {
                return "⌥1 至 ⌥9 已用于快速选取记录"
            }
            if (flags == [.command] && [0, 6, 7, 8, 9, 12, 13, 35, 37, 46, 49].contains(code)) ||
                (flags == [.command, .shift] && [20, 21, 23].contains(code)) {
                return "请避开系统或常用编辑快捷键 \(binding.displayName)"
            }
            if mask == 1 << 17 && ShortcutBinding.key(code, 0).needsTypingProtection {
                return "请使用 ⌃、⌥ 或 ⌘，避免影响正常输入"
            }
        }
        for other in KeySlot.allCases where other != slot && self[other].binding == binding {
            if shared && other.action != nil && slot.action != nil { continue }
            let hint = slot.action != nil && other.action != nil ? "。可开启共用，或另选组合" : "，请另选组合"
            return "与「\(other.title)」冲突" + hint
        }
        return nil
    }
}
