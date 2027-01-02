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

    @MainActor static func display(_ shortcut: CommandShortcut, on layout: KeyboardLayout? = .current(from: .asciiCapable)) -> (printed: String, legends: [String]) {
        let (flags, keys): (NSEvent.ModifierFlags, [String]) =
            switch shortcut {
            case .keyboard(let shortcut): (NSEvent.ModifierFlags(CGEventFlags(shortcut.modifiers.modifiers)), [equivalents[shortcut.commandKey]?.label ?? String(shortcut.key.character).uppercased()])
            case .physical(let shortcut): (shortcut.modifiers, shortcut.keyCodes.sorted().map { code in keyLabel(for: code, on: layout) })
            }
        return display(flags, keys: keys)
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

    static func display(_ modifiers: NSEvent.ModifierFlags, keys: [String] = []) -> (printed: String, legends: [String]) {
        let flags = CGEventFlags(modifiers)
        let lock = modifiers.contains(.capsLock) ? [[Key.Special.capsLock.label]] : []
        let held = [Modifier.control, .option, .shift, .command, .function].filter { flags.contains($0.flag) }
        let symbols = held.map { modifier in
            let left = modifier.rightKey != nil && flags.contains(modifier.key.flag) ? String(localized: "Left \(modifier.symbol)", bundle: .module) : nil
            let right = modifier.rightKey.map { flags.contains($0.flag) } == true ? String(localized: "Right \(modifier.symbol)", bundle: .module) : nil
            let sides = [left, right].compactMap { $0 }
            return sides.isEmpty ? [modifier.symbol] : sides
        }
        let groups = lock + symbols + [keys]
        return (groups.map { $0.joined(separator: "+") }.joined(), groups.flatMap(\.self))
    }

    private static func keyLabel(for keyCode: CGKeyCode, on layout: KeyboardLayout?) -> String {
        var printed: String? { layout?.legend(for: keyCode)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        return Key.Special.byCode[keyCode]?.label ?? printed.flatMap { label in label.isEmpty ? nil : Key.keypad.contains(keyCode) ? "\(label)\u{20E3}" : label }
            ?? String(localized: "Key \(Int(keyCode))", bundle: .module)
    }
}

extension Key.Special {
    private static let titles: [Self: LocalizedStringResource] = [.space: .space, .missionControl: .missionControl, .spotlight: .spotlight, .dictation: .dictation, .doNotDisturb: .doNotDisturb]
    private static let symbols: [Self: String] = [
        .return: "↩", .enter: "⌤", .tab: "⇥", .delete: "⌫", .forwardDelete: "⌦", .escape: "⎋", .clear: "⌧", .home: "↖", .end: "↘", .pageUp: "⇞", .pageDown: "⇟", .left: "←", .right: "→", .down: "↓",
        .up: "↑", .help: "?", .contextualMenu: "▤", .eisu: "英数", .kana: "かな", .globe: "🌐", .fn: "fn", .capsLock: "⇪", .volumeUp: "🔊", .volumeDown: "🔉", .mute: "🔇"
    ]

    var label: String { Self.titles[self].map { String(localized: $0) } ?? Self.symbols[self] ?? rawValue.uppercased() }
}
