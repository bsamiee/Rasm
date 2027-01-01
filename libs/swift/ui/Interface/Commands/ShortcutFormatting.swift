internal import AppKit
internal import CoreGraphics
internal import Foundation
internal import Keyboard
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardShortcut { var commandKey: KeyEquivalent { key == .backspace ? .delete : key } }

enum ShortcutDisplayFormatter: Sendable {
    static let equivalents: [KeyEquivalent: Key.Special] = [
        .return: .return, .tab: .tab, .space: .space, .delete: .delete, .deleteForward: .forwardDelete, .escape: .escape, .clear: .clear, .home: .home, .end: .end, .pageUp: .pageUp,
        .pageDown: .pageDown, .leftArrow: .left, .rightArrow: .right, .upArrow: .up, .downArrow: .down
    ]

    @MainActor static func format(_ shortcut: CommandShortcut, on layout: KeyboardLayout? = .current(from: .asciiCapable)) -> String {
        switch shortcut {
        case .keyboard(let shortcut): format(shortcut)
        case .physical(let shortcut): format(shortcut, on: layout)
        }
    }

    static func format(_ shortcut: KeyboardShortcut) -> String { shortcut.modifiers.modifiers.symbols + (equivalents[shortcut.commandKey]?.label ?? String(shortcut.key.character).uppercased()) }

    static func format(_ shortcut: PhysicalShortcut, on layout: KeyboardLayout?) -> String {
        let keys = shortcut.keyCodes.sorted().map { code in keyLabel(for: code, on: layout) }.joined(separator: "+")
        return symbols(shortcut.modifiers) + keys
    }

    static func format(_ shortcut: SystemShortcut, on layout: KeyboardLayout?) -> String { (shortcut.capsLock ? Key.Special.capsLock.label : "") + format(shortcut.chord, on: layout) }

    static func format(_ chord: KeyChord, on layout: KeyboardLayout?) -> String {
        let key =
            switch chord.key {
            case .special(let special): special.label
            case .character(let character): String(character).uppercased()
            case .code(let code): keyLabel(for: code, on: layout)
            }
        return chord.modifiers.symbols + key
    }

    static func symbols(_ modifiers: NSEvent.ModifierFlags) -> String {
        let flags = CGEventFlags(modifiers)
        let lock = modifiers.contains(.capsLock) ? Key.Special.capsLock.label : ""
        let held = [Modifier.control, .option, .shift, .command, .function].filter { flags.contains($0.flag) }
        let symbols = held.map { modifier in
            let left = modifier.rightKey != nil && flags.contains(modifier.key.flag) ? String(localized: "Left \(modifier.symbol)", bundle: .module) : nil
            let right = modifier.rightKey.map { flags.contains($0.flag) } == true ? String(localized: "Right \(modifier.symbol)", bundle: .module) : nil
            let sides = [left, right].compactMap { $0 }
            return sides.isEmpty ? modifier.symbol : sides.joined(separator: "+")
        }
        return lock + symbols.joined()
    }

    private static func keyLabel(for keyCode: CGKeyCode, on layout: KeyboardLayout?) -> String {
        var printed: String? { layout?.legend(for: keyCode)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        return Key.Special.byCode[keyCode]?.label ?? printed.flatMap { label in label.isEmpty ? nil : Key.keypad.contains(keyCode) ? "\(label)\u{20E3}" : label }
            ?? String(localized: "Key \(Int(keyCode))", bundle: .module)
    }
}

extension Key.Special {
    fileprivate var label: String {
        switch self {
        case .return: "↩"
        case .enter: "⌤"
        case .tab: "⇥"
        case .space: String(localized: LocalizedStringResource.space)
        case .delete: "⌫"
        case .forwardDelete: "⌦"
        case .escape: "⎋"
        case .clear: "⌧"
        case .home: "↖"
        case .end: "↘"
        case .pageUp: "⇞"
        case .pageDown: "⇟"
        case .left: "←"
        case .right: "→"
        case .down: "↓"
        case .up: "↑"
        case .help: "?"
        case .contextualMenu: "▤"
        case .eisu: "英数"
        case .kana: "かな"
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: rawValue.uppercased()
        case .missionControl: String(localized: LocalizedStringResource.missionControl)
        case .spotlight: String(localized: LocalizedStringResource.spotlight)
        case .dictation: String(localized: LocalizedStringResource.dictation)
        case .doNotDisturb: String(localized: LocalizedStringResource.doNotDisturb)
        case .globe: "🌐"
        case .fn: "fn"
        case .capsLock: "⇪"
        case .volumeUp: "🔊"
        case .volumeDown: "🔉"
        case .mute: "🔇"
        }
    }
}
