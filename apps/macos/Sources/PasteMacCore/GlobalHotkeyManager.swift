import Carbon.HIToolbox
import AppKit
import struct SwiftUI.EventModifiers
import struct SwiftUI.KeyEquivalent
import struct SwiftUI.KeyboardShortcut
import PasteCoreBridge

extension QuickPasteModifier {
    var eventFlag: NSEvent.ModifierFlags {
        switch self {
        case .command: .command
        case .control: .control
        case .option: .option
        }
    }

    var displayName: String {
        switch self {
        case .command: "⌘ Command"
        case .control: "⌃ Control"
        case .option: "⌥ Option"
        }
    }

    static let allOptions: [QuickPasteModifier] = [.command, .control, .option]
}

extension PlainTextModifier {
    var eventFlag: NSEvent.ModifierFlags {
        switch self {
        case .shift: .shift
        case .command: QuickPasteModifier.command.eventFlag
        case .control: QuickPasteModifier.control.eventFlag
        case .option: QuickPasteModifier.option.eventFlag
        }
    }

    var displayName: String {
        switch self {
        case .shift: "⇧ Shift"
        case .command: QuickPasteModifier.command.displayName
        case .control: QuickPasteModifier.control.displayName
        case .option: QuickPasteModifier.option.displayName
        }
    }

    static let allOptions: [Self] = [.shift, .command, .control, .option]
}

extension NSEvent.ModifierFlags {
    var shortcutFlags: Self { intersection([.command, .control, .option, .shift]) }
}

enum GlobalShortcut: CaseIterable {
    case history, stack

    var defaultValue: String { self == .history ? "⇧⌘V" : "⇧⌘C" }
    var other: Self { self == .history ? .stack : .history }
    var title: String { self == .history ? "打开 Plio" : "Plio Stack" }

    func value(in settings: Settings) -> String {
        (self == .history ? settings.shortcut : settings.stackShortcut) ?? defaultValue
    }

    // User-defined global shortcuts take priority over the in-session shortcut.
    static func allowsStackPasteAll(in settings: Settings) -> Bool {
        let chord = HotkeyShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey | cmdKey))
        return ![settings.shortcut, settings.stackShortcut].compactMap { $0 }.contains {
            (try? HotkeyShortcut.parse($0)) == chord
        }
    }

    func validate(_ value: String?, against settings: Settings) throws {
        let candidate = try HotkeyShortcut.parse(value ?? defaultValue)
        guard !candidate.isSystemClipboardKey else { throw HotkeyShortcut.Failure.reserved }
        guard candidate != (try? HotkeyShortcut.parse(other.value(in: settings))) else {
            throw HotkeyShortcut.Failure.conflict
        }
    }
}

public struct HotkeyShortcut: Equatable {
    public let keyCode: UInt32
    public let modifiers: UInt32
    public enum Failure: LocalizedError {
        case invalidShortcut, registration(OSStatus), conflict, reserved
        public var errorDescription: String? {
            switch self {
            case .invalidShortcut: "快捷键须包含 ⌘、⌃ 或 ⌥，并搭配一个受支持的按键。"
            case .registration: "系统无法注册此快捷键，请尝试其他组合。"
            case .reserved: "请保留 ⌘C 和 ⌘V 用于复制和粘贴。"
            case .conflict: "此快捷键已经用于另一个操作，请更换组合。"
            }
        }
    }

    var isSystemClipboardKey: Bool {
        modifiers == UInt32(cmdKey) && (keyCode == kVK_ANSI_C || keyCode == kVK_ANSI_V)
    }

    private static let modifierNames: [String: Int] = [
        "cmd": cmdKey, "command": cmdKey, "shift": shiftKey, "ctrl": controlKey,
        "control": controlKey, "opt": optionKey, "alt": optionKey, "option": optionKey
    ]
    private static let keys: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
        "9": kVK_ANSI_9, "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab
    ]

    var menuShortcut: KeyboardShortcut? {
        guard let name = Self.keys.first(where: { UInt32($0.value) == keyCode })?.key else { return nil }
        let key: KeyEquivalent = switch name {
        case "space": .space
        case "return": .return
        case "tab": .tab
        default: KeyEquivalent(Character(name))
        }
        var flags: EventModifiers = []
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return KeyboardShortcut(key, modifiers: flags)
    }

    static func configuration(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> String? {
        guard !flags.isDisjoint(with: [.command, .control, .option]),
              let key = keys.first(where: { $0.value == Int(keyCode) })?.key else { return nil }
        let modifiers: [(NSEvent.ModifierFlags,String)] = [(.control,"ctrl"),(.option,"opt"),(.shift,"shift"),(.command,"cmd")]
        return (modifiers.compactMap { flags.contains($0.0) ? $0.1 : nil } + [key]).joined(separator: "+")
    }

    static func displayTokens(for configuration: String?) -> [String] {
        let raw = configuration ?? "⇧⌘V"
        guard let parsed = try? parse(raw) else { return ["⇧", "⌘", "V"] }
        let modifiers = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        var tokens = modifiers.compactMap { mask, label in
            parsed.modifiers & UInt32(mask) != 0 ? label : nil
        }
        if let keyName = keys.first(where: { UInt32($0.value) == parsed.keyCode })?.key {
            let label = switch keyName {
            case "space": "Space"
            case "return": "↩"
            case "tab": "⇥"
            default: keyName.uppercased()
            }
            tokens.append(label)
        }
        return tokens.isEmpty ? ["⇧", "⌘", "V"] : tokens
    }

    static func displayString(for configuration: String?) -> String {
        displayTokens(for: configuration).joined()
    }

    public static func parse(_ string: String) throws -> Self {
        var normalized = string.lowercased()
        for (symbol, name) in [("⇧", "shift+"), ("⌘", "cmd+"), ("⌥", "option+"), ("⌃", "ctrl+")] {
            normalized = normalized.replacingOccurrences(of: symbol, with: name)
        }
        let parts = normalized.components(separatedBy: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last.flatMap({ keys[$0] }), parts.count > 1 else { throw Failure.invalidShortcut }
        let modifiers = try parts.dropLast().reduce(0) { flags, token in
            guard let bit = modifierNames[token], flags & bit == 0 else { throw Failure.invalidShortcut }
            return flags | bit
        }
        guard modifiers & (cmdKey | controlKey | optionKey) != 0 else { throw Failure.invalidShortcut }
        return .init(keyCode: UInt32(key), modifiers: UInt32(modifiers))
    }
}

@MainActor
public final class GlobalHotkeyManager {
    private let action: () -> Void
    private var handler: EventHandlerRef?
    private var hotkey: EventHotKeyRef?
    private(set) var shortcut: HotkeyShortcut?
    private(set) var registrationID: EventHotKeyID?
    private static let signature: OSType = 0x50737465 // Pste
    private static var nextID: UInt32 = 0

    public init(action: @escaping () -> Void) { self.action = action }

    public func register(_ configuration: String?) throws {
        try register(HotkeyShortcut.parse(configuration ?? "⇧⌘V"))
    }

    // Saved preferences may refer to an unavailable or previously reserved key.
    func restorePoint() -> () throws -> Void {
        let previous = shortcut
        return { [self] in
            if let previous { try register(previous) }
            else { stop() }
        }
    }

    private func register(_ next: HotkeyShortcut) throws {
        guard !next.isSystemClipboardKey else { throw HotkeyShortcut.Failure.reserved }
        guard next != shortcut else { return }
        if handler == nil { try installHandler() }
        Self.nextID &+= 1
        var reference: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: Self.nextID)
        let status = RegisterEventHotKey(next.keyCode, next.modifiers, id, GetApplicationEventTarget(), 0, &reference)
        guard status == noErr else { throw HotkeyShortcut.Failure.registration(status) }
        if let hotkey { UnregisterEventHotKey(hotkey) }
        hotkey = reference
        registrationID = id
        shortcut = next
    }

    private func installHandler() throws {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr else { return result }
            return MainActor.assumeIsolated { manager.handle(id) }
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { throw HotkeyShortcut.Failure.registration(status) }
    }

    private func handle(_ id: EventHotKeyID) -> OSStatus {
        guard id.signature == registrationID?.signature, id.id == registrationID?.id else { return OSStatus(eventNotHandledErr) }
        action()
        return noErr
    }

    public func stop() {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
        hotkey = nil
        handler = nil
        shortcut = nil
        registrationID = nil
    }

    isolated deinit { stop() }
}
